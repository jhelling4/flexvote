-- Copy of every live Flex Vote function, taken 2026-12-26. Run after schema.sql.
SET check_function_bodies = off;

CREATE OR REPLACE FUNCTION public.get_poll(p_access_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_poll public.polls%ROWTYPE;
BEGIN
    SELECT * INTO v_poll
    FROM public.polls p
    WHERE p.access_token = p_access_token
      AND p.status <> 'draft';

    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    IF v_poll.password_hash IS NOT NULL THEN
        RAISE EXCEPTION 'This poll needs a password, which is not supported yet.';
    END IF;
    IF v_poll.typekey IN ('SWBI', 'SOOQ') THEN
        RAISE EXCEPTION 'This type of poll is not supported yet.';
    END IF;

    RETURN jsonb_build_object(
        'id',          v_poll.id,
        'title',       v_poll.title,
        'description', v_poll.description,
        'theme',       v_poll.theme,
        'typekey',     v_poll.typekey,
        'seat_count',  v_poll.seat_count,
        'max_depth',   LEAST(COALESCE((v_poll.config ->> 'max_depth')::integer, v_poll.candidate_count), v_poll.candidate_count),
        'min_depth',   COALESCE((v_poll.config ->> 'min_depth')::integer, 1),
        'closes_at',   v_poll.closes_at,
        'is_open',     v_poll.status = 'open' AND (v_poll.closes_at IS NULL OR v_poll.closes_at > now()),
        'options',     COALESCE((
            SELECT jsonb_agg(jsonb_build_object('id', o.id, 'label', o.label)
                             ORDER BY o.display_order NULLS LAST, o.label)
            FROM public.options o
            WHERE o.poll_id = v_poll.id), '[]'::jsonb)
    );
END;
$function$
;
CREATE OR REPLACE FUNCTION public.pairwise_matrix(p_poll_id uuid)
 RETURNS TABLE(option_a uuid, option_b uuid, a_over_b bigint, b_over_a bigint, margin bigint)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH
    -- all options in this poll
    opts AS (
        SELECT id FROM options WHERE poll_id = p_poll_id
    ),
    -- all ballots in this poll
    poll_ballots AS (
        SELECT id AS ballot_id FROM ballots WHERE poll_id = p_poll_id
    ),
    -- every ordered pair of distinct options
    pairs AS (
        SELECT oa.id AS option_a, ob.id AS option_b
        FROM opts oa
        JOIN opts ob ON oa.id <> ob.id
    ),
    -- for each ballot, the rank it gave each option (NULL = unranked)
    ballot_ranks AS (
        SELECT pb.ballot_id, o.id AS option_id, r.rank
        FROM poll_ballots pb
        CROSS JOIN opts o
        LEFT JOIN rankings r ON r.ballot_id = pb.ballot_id
                            AND r.option_id = o.id
    )
    SELECT
        p.option_a,
        p.option_b,
        -- a is preferred to b on a ballot when:
        --   a is ranked and (b is unranked OR a.rank < b.rank)
        COUNT(*) FILTER (
            WHERE ra.rank IS NOT NULL
              AND (rb.rank IS NULL OR ra.rank < rb.rank)
        )::bigint AS a_over_b,
        -- symmetric for b preferred to a
        COUNT(*) FILTER (
            WHERE rb.rank IS NOT NULL
              AND (ra.rank IS NULL OR rb.rank < ra.rank)
        )::bigint AS b_over_a,
        (
          COUNT(*) FILTER (
            WHERE ra.rank IS NOT NULL
              AND (rb.rank IS NULL OR ra.rank < rb.rank)
          )
          -
          COUNT(*) FILTER (
            WHERE rb.rank IS NOT NULL
              AND (ra.rank IS NULL OR rb.rank < ra.rank)
          )
        )::bigint AS margin
    FROM pairs p
    JOIN poll_ballots pb ON true
    LEFT JOIN ballot_ranks ra ON ra.ballot_id = pb.ballot_id AND ra.option_id = p.option_a
    LEFT JOIN ballot_ranks rb ON rb.ballot_id = pb.ballot_id AND rb.option_id = p.option_b
    GROUP BY p.option_a, p.option_b;
$function$
;
CREATE OR REPLACE FUNCTION public.poll_depth_params(p_poll_id uuid)
 RETURNS TABLE(candidate_count integer, seat_count integer, full_depth integer, limited_min integer, limited_max integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    SELECT
        p.candidate_count,
        p.seat_count,
        p.candidate_count                                         AS full_depth,
        p.seat_count                                              AS limited_min,
        GREATEST(p.seat_count, (p.candidate_count + 1) / 2)       AS limited_max
    FROM polls p
    WHERE p.id = p_poll_id;
$function$
;
CREATE OR REPLACE FUNCTION public.rp_locked_edges(p_poll_id uuid)
 RETURNS TABLE(lock_seq bigint, winner uuid, loser uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v         RECORD;
    v_reach   boolean;
    v_seq     bigint := 0;
BEGIN
    -- Temp table to accumulate locked edges as we go.
    CREATE TEMP TABLE _locked (
        lock_seq bigint,
        winner   uuid,
        loser    uuid
    ) ON COMMIT DROP;

    -- Walk victories in Tideman lock order.
    FOR v IN
        SELECT rv.winner, rv.loser
        FROM rp_victories(p_poll_id) rv
        ORDER BY rv.lock_order
    LOOP
        -- Would locking v.winner -> v.loser create a cycle?
        -- It would iff the loser can ALREADY reach the winner
        -- through edges locked so far.
        WITH RECURSIVE reach AS (
            -- start from the loser, follow locked edges forward
            SELECT l.loser AS node
            FROM _locked l
            WHERE l.winner = v.loser
            UNION
            SELECT l.loser
            FROM _locked l
            JOIN reach ON l.winner = reach.node
        )
        SELECT EXISTS (SELECT 1 FROM reach WHERE node = v.winner)
        INTO v_reach;

        IF NOT v_reach THEN
            -- Safe to lock: does not create a cycle.
            v_seq := v_seq + 1;
            INSERT INTO _locked (lock_seq, winner, loser)
            VALUES (v_seq, v.winner, v.loser);
        END IF;
        -- else: skip (locking would create a cycle)
    END LOOP;

    RETURN QUERY
    SELECT l.lock_seq, l.winner, l.loser
    FROM _locked l
    ORDER BY l.lock_seq;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.rp_ranking(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_pos  bigint := 0;
    v_next uuid;
BEGIN
    -- Precompute all tiebreak signals per option.
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH depth AS (
        SELECT COALESCE((config->>'max_depth')::int, candidate_count) AS d
        FROM polls WHERE id = p_poll_id
    ),
    ranked_any AS (
        SELECT DISTINCT r.option_id AS oid
        FROM rankings r JOIN ballots b ON b.id = r.ballot_id
        WHERE b.poll_id = p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(
            CASE WHEN pm.margin > 0 THEN 3
                 WHEN pm.margin = 0
                      AND o.id IN (SELECT oid FROM ranked_any)
                      AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                 ELSE 0 END),0)::bigint AS copeland,
          COALESCE(SUM(pm.margin),0)::bigint AS differential
        FROM options o
        LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a = o.id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    ),
    firsts AS (
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank = 1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id = o.id
        LEFT JOIN ballots  b ON b.id = r.ballot_id AND b.poll_id = p_poll_id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    ),
    ccount_lp AS ( SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id ),
    bcount_lp AS (
        SELECT b.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots b JOIN rankings r ON r.ballot_id=b.id
        WHERE b.poll_id=p_poll_id GROUP BY b.id
    ),
    lasts AS (   -- two-case static last-place (unranked takes precedence)
        SELECT o.id AS oid,
          ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked < (SELECT n FROM ccount_lp)
              AND NOT EXISTS ( SELECT 1 FROM rankings r3
                WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id ) )
          + ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked = (SELECT n FROM ccount_lp)
              AND EXISTS ( SELECT 1 FROM rankings r2
                WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                  AND r2.rank=bc.worst ) )
          ::bigint AS lv
        FROM options o WHERE o.poll_id = p_poll_id
    ),
    borda AS (
        SELECT o.id AS oid,
               COALESCE(SUM((SELECT d FROM depth) + 1 - r.rank),0)::bigint AS bpts
        FROM options o
        LEFT JOIN rankings r ON r.option_id = o.id
        LEFT JOIN ballots  b ON b.id = r.ballot_id AND b.poll_id = p_poll_id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    )
    SELECT o.id AS oid, o.label AS lbl,
           c.copeland, c.differential, f.fv AS firstv, l.lv AS lastv, bo.bpts,
           md5(p_poll_id::text || o.id::text) AS seed
    FROM options o
    JOIN cope c   ON c.oid = o.id
    JOIN firsts f ON f.oid = o.id
    JOIN lasts l  ON l.oid = o.id
    JOIN borda bo ON bo.oid = o.id
    WHERE o.poll_id = p_poll_id;

    -- Remaining options and locked edges.
    CREATE TEMP TABLE _remaining ON COMMIT DROP AS
    SELECT id AS oid FROM options WHERE poll_id = p_poll_id;

    CREATE TEMP TABLE _edges ON COMMIT DROP AS
    SELECT winner, loser FROM rp_locked_edges(p_poll_id);

    CREATE TEMP TABLE _result (rank_position bigint, oid uuid) ON COMMIT DROP;

    LOOP
        EXIT WHEN NOT EXISTS (SELECT 1 FROM _remaining);

        -- Among sources (not beaten by any remaining option), pick the
        -- best by the full tiebreak chain.
        SELECT s.oid
        INTO v_next
        FROM _remaining r
        JOIN _sig s ON s.oid = r.oid
        WHERE NOT EXISTS (
            SELECT 1 FROM _edges e
            JOIN _remaining rr ON rr.oid = e.winner
            WHERE e.loser = r.oid
        )
        ORDER BY
            s.copeland     DESC,   -- step 2
            s.differential DESC,   -- step 3
            s.firstv       DESC,   -- step 4
            s.lastv        ASC,    -- step 5
            s.bpts         DESC,   -- step 6
            s.seed                 -- step 7 (silent terminal)
        LIMIT 1;

        v_pos := v_pos + 1;
        INSERT INTO _result VALUES (v_pos, v_next);
        DELETE FROM _remaining WHERE oid = v_next;
    END LOOP;

    RETURN QUERY
    SELECT res.rank_position, res.oid, o.label
    FROM _result res JOIN options o ON o.id = res.oid
    ORDER BY res.rank_position;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.rp_victories(p_poll_id uuid)
 RETURNS TABLE(lock_order bigint, winner uuid, loser uuid, winner_label text, loser_label text, margin bigint, loser_votes bigint)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH pm AS (
        SELECT * FROM pairwise_matrix(p_poll_id)
    ),
    -- Keep only one row per unordered pair: the winning direction.
    -- pm has both (a,b) and (b,a); pick the row where a_over_b > b_over_a.
    victories AS (
        SELECT
            pm.option_a AS winner,
            pm.option_b AS loser,
            (pm.a_over_b - pm.b_over_a)::bigint AS margin,
            pm.b_over_a::bigint AS loser_votes
        FROM pm
        WHERE pm.a_over_b > pm.b_over_a      -- strict victory in this direction
    )
    SELECT
        ROW_NUMBER() OVER (
            ORDER BY
                v.margin DESC,               -- Tideman 1
                v.loser_votes ASC,           -- Tideman 2
                md5(p_poll_id::text || v.winner::text || v.loser::text)  -- Tideman 3
        )::bigint AS lock_order,
        v.winner,
        v.loser,
        ow.label AS winner_label,
        ol.label AS loser_label,
        v.margin,
        v.loser_votes
    FROM victories v
    JOIN options ow ON ow.id = v.winner
    JOIN options ol ON ol.id = v.loser
    ORDER BY lock_order;
$function$
;
CREATE OR REPLACE FUNCTION public.stv_stage1(p_poll_id uuid)
 RETURNS TABLE(option_id uuid, label text, cv numeric, quota numeric, crosses boolean)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH params AS (
        SELECT (SELECT COUNT(*) FROM ballots WHERE poll_id = p_poll_id)::numeric AS b,
               (SELECT seat_count FROM polls WHERE id = p_poll_id)::numeric AS s
    ),
    q AS (
        SELECT ROUND(b/(s+1), 6) AS d FROM params
    ),
    -- each ballot's top continuing candidate (Stage 1: nobody elim/elected,
    -- so it's simply rank 1). All weights = 1.0.
    tops AS (
        SELECT b.id AS ballot_id,
               (SELECT r.option_id FROM rankings r
                WHERE r.ballot_id = b.id
                ORDER BY r.rank LIMIT 1) AS top_oid
        FROM ballots b
        WHERE b.poll_id = p_poll_id
    ),
    counts AS (
        SELECT top_oid AS oid, SUM(1.0)::numeric AS cv
        FROM tops WHERE top_oid IS NOT NULL
        GROUP BY top_oid
    )
    SELECT o.id, o.label,
           ROUND(COALESCE(c.cv,0),6) AS cv,
           (SELECT d FROM q) AS quota,
           (COALESCE(c.cv,0) > (SELECT d FROM q)) AS crosses
    FROM options o
    LEFT JOIN counts c ON c.oid = o.id
    WHERE o.poll_id = p_poll_id
    ORDER BY cv DESC, o.label;
$function$
;
CREATE OR REPLACE FUNCTION public.stv_stage2_test(p_poll_id uuid, p_transfer_oid uuid)
 RETURNS TABLE(ballot_label text, old_weight numeric, new_weight numeric, flowed_to text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_b     numeric;
    v_s     numeric;
    v_quota numeric;
    v_cv numeric; v_cs numeric; v_ct numeric; v_cp numeric; v_cn numeric;
BEGIN
    SELECT COUNT(*) INTO v_b FROM ballots WHERE poll_id=p_poll_id;
    SELECT seat_count INTO v_s FROM polls WHERE id=p_poll_id;
    v_quota := ROUND(v_b/(v_s+1),6);

    -- State: only A elected, nothing eliminated, all weights 1.0.
    CREATE TEMP TABLE _elected ON COMMIT DROP AS SELECT p_transfer_oid AS oid;
    CREATE TEMP TABLE _eliminated (oid uuid) ON COMMIT DROP;
    CREATE TEMP TABLE _weights ON COMMIT DROP AS
      SELECT id AS ballot_id, 1.0::numeric AS weight
      FROM ballots WHERE poll_id=p_poll_id;

    -- Ballots sitting on the transferring candidate = those whose FIRST
    -- preference is A (since nothing else elected/eliminated, top continuing
    -- among non-eliminated, allowing A itself, is A).
    CREATE TEMP TABLE _moving ON COMMIT DROP AS
    SELECT w.ballot_id, w.weight,
           (SELECT r2.option_id FROM rankings r2
            WHERE r2.ballot_id=w.ballot_id
              AND r2.rank > (SELECT r1.rank FROM rankings r1
                             WHERE r1.ballot_id=w.ballot_id AND r1.option_id=p_transfer_oid)
              AND r2.option_id NOT IN (SELECT oid FROM _elected)
              AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
            ORDER BY r2.rank LIMIT 1) AS next_oid
    FROM _weights w
    WHERE (SELECT r.option_id FROM rankings r
           WHERE r.ballot_id=w.ballot_id
             AND r.option_id NOT IN (SELECT oid FROM _eliminated)
           ORDER BY r.rank LIMIT 1) = p_transfer_oid;

    SELECT COALESCE(SUM(weight),0) INTO v_cv FROM _moving;
    v_cs := v_cv - v_quota;
    SELECT COALESCE(SUM(weight),0) INTO v_ct FROM _moving WHERE next_oid IS NOT NULL;
    v_cp := ROUND(v_ct/v_cv,6);
    v_cn := ROUND(v_cp*v_cs,6);

    RETURN QUERY
    SELECT ob.voter_name AS ballot_label,
           m.weight AS old_weight,
           CASE WHEN m.next_oid IS NOT NULL
                THEN ROUND((m.weight/v_ct)*v_cn,6)
                ELSE 0 END AS new_weight,
           (SELECT o.label FROM options o WHERE o.id=m.next_oid) AS flowed_to
    FROM _moving m
    JOIN ballots ob ON ob.id=m.ballot_id
    ORDER BY ob.voter_name;

    -- also raise the computed aggregates as a notice for verification
    RAISE NOTICE 'cv=% cs=% ct=% cp=% cn=% quota=%', v_cv, v_cs, v_ct, v_cp, v_cn, v_quota;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.submit_ballot(p_access_token text, p_voter_name text, p_ranking uuid[])
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_poll   public.polls%ROWTYPE;
    v_name   text := NULLIF(btrim(p_voter_name), '');
    v_count  integer := COALESCE(cardinality(p_ranking), 0);
    v_max    integer;
    v_ballot uuid;
BEGIN
    -- The share lock stops the poll being closed halfway through a save.
    SELECT * INTO v_poll
    FROM public.polls p
    WHERE p.access_token = p_access_token
      AND p.status <> 'draft'
    FOR SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Poll not found.';
    END IF;
    IF v_poll.password_hash IS NOT NULL THEN
        RAISE EXCEPTION 'This poll needs a password, which is not supported yet.';
    END IF;
    IF v_poll.typekey IN ('SWBI', 'SOOQ') THEN
        RAISE EXCEPTION 'This type of poll is not supported yet.';
    END IF;
    IF v_poll.status <> 'open' OR v_poll.closes_at <= now() THEN
        RAISE EXCEPTION 'This poll is closed.';
    END IF;
    IF length(v_name) > 80 THEN
        RAISE EXCEPTION 'Please use a name of 80 characters or fewer.';
    END IF;

    v_max := LEAST(COALESCE((v_poll.config ->> 'max_depth')::integer, v_poll.candidate_count), v_poll.candidate_count);
    IF v_count = 0 THEN
        RAISE EXCEPTION 'Rank at least one option.';
    END IF;
    IF v_count > v_max THEN
        RAISE EXCEPTION 'You can rank at most % options.', v_max;
    END IF;
    IF v_count < (v_poll.config ->> 'min_depth')::integer THEN
        RAISE EXCEPTION 'Rank at least % options.', v_poll.config ->> 'min_depth';
    END IF;
    IF (SELECT count(DISTINCT x) FROM unnest(p_ranking) AS x) <> v_count THEN
        RAISE EXCEPTION 'Each option can only be ranked once.';
    END IF;
    IF (SELECT count(*) FROM public.options o
        WHERE o.poll_id = v_poll.id AND o.id = ANY (p_ranking)) <> v_count THEN
        RAISE EXCEPTION 'One of those options is not part of this poll.';
    END IF;

    INSERT INTO public.ballots (poll_id, voter_name)
    VALUES (v_poll.id, v_name)
    RETURNING id INTO v_ballot;

    INSERT INTO public.rankings (ballot_id, option_id, rank)
    SELECT v_ballot, t.option_id, t.pos::integer
    FROM unnest(p_ranking) WITH ORDINALITY AS t(option_id, pos);

    RETURN v_ballot;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_baldwin_core(p_poll_id uuid, p_targets integer)
 RETURNS TABLE(round_num integer, option_id uuid, label text, borda_score bigint, event text, decided_by text, tied_count integer, copeland_score bigint, first_votes bigint, last_votes bigint, prev_borda_score bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_round   int := 0;
    v_depth   int;
    v_active  int;
    v_lowest  bigint;
    v_tied    int;
    v_loser   uuid;
    v_decided text;
BEGIN
    SELECT COALESCE((config->>'max_depth')::int, candidate_count)
      INTO v_depth FROM polls WHERE id = p_poll_id;

    -- Static tiebreak signals (Copeland 3/1/0, initial first-place, Coombs last-place).
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH ranked_any AS (
        SELECT DISTINCT r.option_id AS oid
        FROM rankings r JOIN ballots b ON b.id=r.ballot_id
        WHERE b.poll_id=p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(CASE WHEN pm.margin>0 THEN 3
                            WHEN pm.margin=0
                                 AND o.id IN (SELECT oid FROM ranked_any)
                                 AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                            ELSE 0 END),0)::bigint AS copeland
        FROM options o
        LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=o.id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    firsts AS (
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank=1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    ballot_worst AS (
        SELECT b.id AS ballot_id, MAX(r.rank) AS worst_rank
        FROM ballots b JOIN rankings r ON r.ballot_id=b.id
        WHERE b.poll_id=p_poll_id GROUP BY b.id
    ),
    coombs AS (
        SELECT o.id AS oid,
          ( SELECT COUNT(*) FROM ballot_worst bw
            JOIN rankings r2 ON r2.ballot_id=bw.ballot_id
                            AND r2.option_id=o.id AND r2.rank=bw.worst_rank )
          + ( SELECT COUNT(*) FROM ballot_worst bw
            WHERE NOT EXISTS (SELECT 1 FROM rankings r3
              WHERE r3.ballot_id=bw.ballot_id AND r3.option_id=o.id) )::bigint AS lastvotes
        FROM options o WHERE o.poll_id=p_poll_id
    )
    SELECT o.id AS oid, o.label AS lbl,
           c.copeland, f.fv AS firstv, cm.lastvotes,
           md5(p_poll_id::text||o.id::text) AS seed
    FROM options o
    JOIN cope c ON c.oid=o.id
    JOIN firsts f ON f.oid=o.id
    JOIN coombs cm ON cm.oid=o.id
    WHERE o.poll_id=p_poll_id;

    CREATE TEMP TABLE _elim (oid uuid) ON COMMIT DROP;

    CREATE TEMP TABLE _rounds (
        round_num int, oid uuid, borda_score bigint,
        event text, decided_by text, tied_count int
    ) ON COMMIT DROP;

    LOOP
        v_round := v_round + 1;

        -- Recompute Borda by rank-compression among survivors.
        CREATE TEMP TABLE _bord ON COMMIT DROP AS
        WITH surviving AS (
            SELECT o.id AS oid FROM options o
            WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim)
        ),
        -- each ballot's surviving ranked candidates, with compressed position
        compressed AS (
            SELECT r.ballot_id, r.option_id,
                   ROW_NUMBER() OVER (PARTITION BY r.ballot_id ORDER BY r.rank) AS pos
            FROM rankings r
            JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
            WHERE r.option_id IN (SELECT oid FROM surviving)
        )
        SELECT s.oid,
               COALESCE(SUM(v_depth + 1 - comp.pos),0)::bigint AS borda
        FROM surviving s
        LEFT JOIN compressed comp ON comp.option_id=s.oid
        GROUP BY s.oid;

        -- Record this round's recomputed Borda for all survivors.
        INSERT INTO _rounds (round_num, oid, borda_score, event, decided_by, tied_count)
        SELECT v_round, bd.oid, bd.borda, NULL, NULL, NULL
        FROM _bord bd;

        SELECT COUNT(*) INTO v_active
        FROM options o WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim);

        -- Stop when we've reached the target number of survivors -> winners.
        IF v_active <= p_targets THEN
            UPDATE _rounds SET event='winner'
            WHERE _rounds.round_num=v_round;
            DROP TABLE _bord;
            EXIT;
        END IF;

        -- Lowest recomputed Borda
        SELECT MIN(bd.borda) INTO v_lowest FROM _bord bd;
        SELECT COUNT(*) INTO v_tied FROM _bord bd WHERE bd.borda=v_lowest;

        -- Pick loser via tiebreak chain (main ORDER BY = steps 1,3,4,5,6).
        SELECT tie.oid INTO v_loser
        FROM (
            SELECT bd.oid, s.copeland, s.firstv, s.lastvotes, s.seed
            FROM _bord bd JOIN _sig s ON s.oid=bd.oid
            WHERE bd.borda=v_lowest
        ) tie
        ORDER BY
            (SELECT pr.borda_score FROM _rounds pr
             WHERE pr.oid=tie.oid AND pr.round_num=v_round-1) ASC NULLS LAST, -- step1 backward
            tie.copeland ASC,      -- step3
            tie.firstv ASC,        -- step4
            tie.lastvotes DESC,    -- step5
            tie.seed               -- step6
        LIMIT 1;

        -- Determine decided_by diagnosis.
        IF v_tied = 1 THEN
            v_decided := 'sole';
        ELSE
            -- Was it separated by backward? (loser has strictly lowest prior-round borda)
            v_decided := 'chain';  -- default; refined below
            -- Step 2 head-to-head override for exactly-two ties whose
            -- prior-round borda is equal.
            IF v_tied = 2 THEN
                DECLARE
                    a uuid; b uuid; ab bigint; ba bigint; pba bigint; pbb bigint;
                BEGIN
                    SELECT a_id,b_id INTO a,b FROM (
                        SELECT (array_agg(bd.oid ORDER BY bd.oid::text))[1] AS a_id,
                               (array_agg(bd.oid ORDER BY bd.oid::text))[2] AS b_id
                        FROM _bord bd WHERE bd.borda=v_lowest
                    ) pair;
                    SELECT pr.borda_score INTO pba FROM _rounds pr WHERE pr.oid=a AND pr.round_num=v_round-1;
                    SELECT pr.borda_score INTO pbb FROM _rounds pr WHERE pr.oid=b AND pr.round_num=v_round-1;
                    IF pba IS NOT DISTINCT FROM pbb THEN
                        SELECT pm.a_over_b, pm.b_over_a INTO ab, ba
                        FROM pairwise_matrix(p_poll_id) pm
                        WHERE pm.option_a=a AND pm.option_b=b;
                        IF ab > ba THEN v_loser := b; v_decided := 'head_to_head';
                        ELSIF ba > ab THEN v_loser := a; v_decided := 'head_to_head';
                        END IF;
                    ELSE
                        v_decided := 'backward';
                    END IF;
                END;
            END IF;
        END IF;

        UPDATE _rounds SET event='eliminated', decided_by=v_decided, tied_count=v_tied
        WHERE _rounds.round_num=v_round AND _rounds.oid=v_loser;

        INSERT INTO _elim VALUES (v_loser);
        DROP TABLE _bord;
    END LOOP;

    DROP TABLE IF EXISTS _bord;

    RETURN QUERY
    SELECT rd.round_num, rd.oid, o.label, rd.borda_score, rd.event,
           rd.decided_by, rd.tied_count,
           sg.copeland, sg.firstv, sg.lastvotes,
           prev.borda_score AS prev_borda_score
    FROM _rounds rd
    JOIN options o ON o.id=rd.oid
    JOIN _sig sg ON sg.oid=rd.oid
    LEFT JOIN _rounds prev ON prev.oid=rd.oid AND prev.round_num=rd.round_num-1
    ORDER BY rd.round_num, rd.borda_score ASC, o.label;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_bucklin_core(p_poll_id uuid, p_multi boolean)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text, bucklin_total bigint, prev_bucklin_total bigint, crossed_round integer, copeland_score bigint, first_votes bigint, borda_score bigint, last_votes bigint, is_winner boolean, decided_by text, tiebreak_note text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_ballots   int;
    v_seats     int;
    v_threshold int;
    v_depth     int;
    v_window    int := 0;
    v_maxdepth  int;
    v_crossed   int;
    v_target    int;
BEGIN
    SELECT COUNT(*) INTO v_ballots FROM ballots WHERE poll_id = p_poll_id;
    SELECT seat_count INTO v_seats FROM polls WHERE id = p_poll_id;
    SELECT COALESCE((config->>'max_depth')::int, candidate_count)
      INTO v_depth FROM polls WHERE id = p_poll_id;

    IF p_multi THEN
        v_threshold := floor(v_ballots::numeric/(v_seats+1))::int + 1;  -- Droop
        v_target := v_seats;
    ELSE
        v_threshold := floor(v_ballots::numeric/2)::int + 1;            -- majority
        v_target := 1;
    END IF;

    SELECT COALESCE(MAX(r.rank),1) INTO v_maxdepth
    FROM rankings r JOIN ballots b ON b.id=r.ballot_id
    WHERE b.poll_id=p_poll_id;

    CREATE TEMP TABLE _cross (oid uuid, crossed_round int) ON COMMIT DROP;

    LOOP
        v_window := v_window + 1;
        EXIT WHEN v_window > v_maxdepth;

        INSERT INTO _cross (oid, crossed_round)
        SELECT t.oid, v_window
        FROM (
            SELECT r.option_id AS oid, COUNT(DISTINCT r.ballot_id) AS tot
            FROM rankings r JOIN ballots b ON b.id=r.ballot_id
            WHERE b.poll_id=p_poll_id AND r.rank <= v_window
            GROUP BY r.option_id
        ) t
        WHERE t.tot >= v_threshold
          AND t.oid NOT IN (SELECT oid FROM _cross);

        SELECT COUNT(*) INTO v_crossed FROM _cross;
        EXIT WHEN v_crossed >= v_target;
    END LOOP;

    IF v_window > v_maxdepth THEN v_window := v_maxdepth; END IF;

    -- Final-window total AND previous-window total (cumulative count at
    -- window-1). prev is 0 when v_window = 1.
    CREATE TEMP TABLE _final ON COMMIT DROP AS
    SELECT o.id AS oid,
           COALESCE((SELECT COUNT(DISTINCT r.ballot_id)
                     FROM rankings r JOIN ballots b ON b.id=r.ballot_id
                     WHERE b.poll_id=p_poll_id AND r.option_id=o.id AND r.rank<=v_window),0)::bigint AS tot,
           COALESCE((SELECT COUNT(DISTINCT r.ballot_id)
                     FROM rankings r JOIN ballots b ON b.id=r.ballot_id
                     WHERE b.poll_id=p_poll_id AND r.option_id=o.id AND r.rank<=v_window-1),0)::bigint AS prev_tot
    FROM options o WHERE o.poll_id=p_poll_id;

    -- Static tiebreak signals.
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH ranked_any AS (
        SELECT DISTINCT r.option_id AS oid FROM rankings r
        JOIN ballots b ON b.id=r.ballot_id WHERE b.poll_id=p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(CASE WHEN pm.margin>0 THEN 3
                            WHEN pm.margin=0
                                 AND o.id IN (SELECT oid FROM ranked_any)
                                 AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                            ELSE 0 END),0)::bigint AS copeland
        FROM options o LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=o.id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    firsts AS (
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank=1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    borda AS (
        SELECT o.id AS oid, COALESCE(SUM(v_depth+1-r.rank),0)::bigint AS bpts
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    ccount_lp AS ( SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id ),
    bcount_lp AS (
        SELECT b.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots b JOIN rankings r ON r.ballot_id=b.id
        WHERE b.poll_id=p_poll_id GROUP BY b.id
    ),
    coombs AS (   -- two-case static last-place (unranked takes precedence)
        SELECT o.id AS oid,
          ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked < (SELECT n FROM ccount_lp)
              AND NOT EXISTS (SELECT 1 FROM rankings r3
                WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id) )
          + ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked = (SELECT n FROM ccount_lp)
              AND EXISTS (SELECT 1 FROM rankings r2
                WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                  AND r2.rank=bc.worst) )::bigint AS lastvotes
        FROM options o WHERE o.poll_id=p_poll_id
    )
    SELECT o.id AS oid, o.label AS lbl,
           c.copeland, f.fv AS firstv, bo.bpts, cm.lastvotes,
           md5(p_poll_id::text||o.id::text) AS seed
    FROM options o
    JOIN cope c ON c.oid=o.id JOIN firsts f ON f.oid=o.id
    JOIN borda bo ON bo.oid=o.id JOIN coombs cm ON cm.oid=o.id
    WHERE o.poll_id=p_poll_id;

    RETURN QUERY
    WITH ranked AS (
        SELECT fn.oid AS r_oid, fn.tot AS r_tot, fn.prev_tot AS r_prev,
               cr.crossed_round AS cr_round,
               s.copeland AS r_cope, s.firstv AS r_first,
               s.bpts AS r_borda, s.lastvotes AS r_last, s.seed AS r_seed,
               (cr.crossed_round IS NOT NULL) AS r_crossed
        FROM _final fn
        LEFT JOIN _cross cr ON cr.oid=fn.oid
        JOIN _sig s ON s.oid=fn.oid
    ),
    -- Tie groups keyed by everything ABOVE head-to-head in the chain:
    -- crossed, crossing round (MW), total, prev-total, first-place.
    -- Head-to-head only separates members of an exactly-two such group.
    tie_groups AS (
        SELECT r_oid,
               r_crossed,
               (CASE WHEN p_multi THEN cr_round ELSE 0 END) AS grp_round,
               r_tot, r_prev, r_first,
               COUNT(*) OVER (PARTITION BY r_crossed,
                                           (CASE WHEN p_multi THEN cr_round ELSE 0 END),
                                           r_tot, r_prev, r_first) AS grp_size
        FROM ranked
    ),
    h2h AS (
        SELECT tg.r_oid, tg.grp_size,
            CASE
              WHEN tg.grp_size = 2 THEN (
                  SELECT CASE
                           WHEN pm.a_over_b > pm.b_over_a THEN 0.0
                           WHEN pm.a_over_b < pm.b_over_a THEN 1.0
                           ELSE 0.5 END
                  FROM tie_groups partner
                  JOIN pairwise_matrix(p_poll_id) pm
                    ON pm.option_a = tg.r_oid AND pm.option_b = partner.r_oid
                  WHERE partner.r_crossed = tg.r_crossed
                    AND partner.grp_round IS NOT DISTINCT FROM tg.grp_round
                    AND partner.r_tot  = tg.r_tot
                    AND partner.r_prev = tg.r_prev
                    AND partner.r_first= tg.r_first
                    AND partner.r_oid <> tg.r_oid
                  LIMIT 1
              )
              ELSE 0.5
            END AS h2h_rank
        FROM tie_groups tg
    ),
    ordered AS (
        SELECT ranked.*, h.h2h_rank, h.grp_size,
            ROW_NUMBER() OVER (
                ORDER BY
                    ranked.r_crossed DESC,                                   -- 1
                    CASE WHEN p_multi THEN ranked.cr_round ELSE 0 END ASC NULLS LAST, -- 2
                    ranked.r_tot  DESC,                                      -- 3
                    ranked.r_prev DESC,                                      -- 4 NEW
                    ranked.r_first DESC,                                     -- 5 promoted
                    h.h2h_rank ASC,                                         -- 6
                    ranked.r_cope DESC,                                      -- 7
                    ranked.r_borda DESC,                                     -- 8
                    ranked.r_last ASC,                                       -- 9
                    ranked.r_seed                                            -- 10
            ) AS pos
        FROM ranked
        JOIN h2h h ON h.r_oid = ranked.r_oid
    ),
    with_prev AS (
        SELECT ordered.*,
               LAG(ordered.r_crossed) OVER (ORDER BY ordered.pos) AS p_crossed,
               LAG(ordered.cr_round)  OVER (ORDER BY ordered.pos) AS p_round,
               LAG(ordered.r_tot)     OVER (ORDER BY ordered.pos) AS p_tot,
               LAG(ordered.r_prev)    OVER (ORDER BY ordered.pos) AS p_prev,
               LAG(ordered.r_first)   OVER (ORDER BY ordered.pos) AS p_first,
               LAG(ordered.r_oid)     OVER (ORDER BY ordered.pos) AS p_oid
        FROM ordered
    )
    SELECT wp.pos::bigint, wp.r_oid,
           (SELECT o2.label FROM options o2 WHERE o2.id=wp.r_oid),
           wp.r_tot, wp.r_prev, wp.cr_round, wp.r_cope,
           wp.r_first, wp.r_borda, wp.r_last,
           (wp.pos <= v_target) AS is_winner,
           -- decided_by: 'sole' if cleanly separated from the row above on any
           -- step 1-5; 'direct_h2h' only inside a genuine 2-way tie; else 'chain'.
           CASE
             WHEN wp.p_oid IS NULL THEN 'sole'
             WHEN wp.p_crossed IS DISTINCT FROM wp.r_crossed
               OR (p_multi AND wp.p_round IS DISTINCT FROM wp.cr_round)
               OR wp.p_tot   IS DISTINCT FROM wp.r_tot
               OR wp.p_prev  IS DISTINCT FROM wp.r_prev
               OR wp.p_first IS DISTINCT FROM wp.r_first
               THEN 'sole'
             WHEN wp.grp_size = 2
               AND (SELECT pm.a_over_b <> pm.b_over_a
                    FROM pairwise_matrix(p_poll_id) pm
                    WHERE pm.option_a=wp.r_oid AND pm.option_b=wp.p_oid)
               THEN 'direct_h2h'
             ELSE 'chain'
           END AS decided_by,
           CASE
             WHEN wp.p_oid IS NOT NULL
               AND wp.grp_size = 2
               AND wp.p_crossed IS NOT DISTINCT FROM wp.r_crossed
               AND (NOT p_multi OR wp.p_round IS NOT DISTINCT FROM wp.cr_round)
               AND wp.p_tot   IS NOT DISTINCT FROM wp.r_tot
               AND wp.p_prev  IS NOT DISTINCT FROM wp.r_prev
               AND wp.p_first IS NOT DISTINCT FROM wp.r_first
               AND (SELECT pm.a_over_b <> pm.b_over_a
                    FROM pairwise_matrix(p_poll_id) pm
                    WHERE pm.option_a=wp.p_oid AND pm.option_b=wp.r_oid)
               THEN (SELECT (SELECT o3.label FROM options o3 WHERE o3.id=wp.p_oid)
                            || ' beat ' || (SELECT o4.label FROM options o4 WHERE o4.id=wp.r_oid)
                            || ' directly ' || GREATEST(pm.a_over_b,pm.b_over_a)
                            || '-' || LEAST(pm.a_over_b,pm.b_over_a)
                     FROM pairwise_matrix(p_poll_id) pm
                     WHERE pm.option_a=wp.p_oid AND pm.option_b=wp.r_oid)
             ELSE NULL
           END AS tiebreak_note
    FROM with_prev wp
    ORDER BY wp.pos;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_mwba(p_poll_id uuid)
 RETURNS TABLE(round_num integer, option_id uuid, label text, borda_score bigint, event text, decided_by text, tied_count integer, copeland_score bigint, first_votes bigint, last_votes bigint, prev_borda_score bigint)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$ SELECT * FROM tally_baldwin_core(p_poll_id,
        (SELECT seat_count FROM polls WHERE id=p_poll_id)); $function$
;
CREATE OR REPLACE FUNCTION public.tally_mwbo(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text, borda_score bigint, copeland_score bigint, differential bigint, first_votes bigint, last_votes bigint, decided_by text, tiebreak_note text, is_winner boolean)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH depth AS (
        SELECT COALESCE((config->>'max_depth')::int, candidate_count) AS d
        FROM polls WHERE id = p_poll_id
    ),
    ss AS ( SELECT seat_count AS seats FROM polls WHERE id = p_poll_id ),
    ranked_any AS (
        SELECT DISTINCT r.option_id AS oid
        FROM rankings r JOIN ballots b ON b.id = r.ballot_id
        WHERE b.poll_id = p_poll_id
    ),
    scored AS (
        SELECT o.id AS oid, o.label AS lbl,
               COALESCE(SUM((SELECT d FROM depth) + 1 - r.rank), 0)::bigint AS borda
        FROM options o
        LEFT JOIN rankings r ON r.option_id = o.id
        LEFT JOIN ballots  b ON b.id = r.ballot_id AND b.poll_id = p_poll_id
        WHERE o.poll_id = p_poll_id GROUP BY o.id, o.label
    ),
    firsts AS (
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank = 1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id = o.id
        LEFT JOIN ballots  b ON b.id = r.ballot_id AND b.poll_id = p_poll_id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    ),
    ccount_lp AS ( SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id ),
    bcount_lp AS (
        SELECT b.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots b JOIN rankings r ON r.ballot_id=b.id
        WHERE b.poll_id=p_poll_id GROUP BY b.id
    ),
    lasts AS (   -- two-case static last-place (unranked takes precedence)
        SELECT o.id AS oid,
          ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked < (SELECT n FROM ccount_lp)
              AND NOT EXISTS ( SELECT 1 FROM rankings r3
                WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id ) )
          + ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked = (SELECT n FROM ccount_lp)
              AND EXISTS ( SELECT 1 FROM rankings r2
                WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                  AND r2.rank=bc.worst ) )
          ::bigint AS lv
        FROM options o WHERE o.poll_id = p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(
            CASE
              WHEN pm.margin > 0 THEN 3
              WHEN pm.margin = 0
                   AND o.id IN (SELECT oid FROM ranked_any)
                   AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
              ELSE 0
            END
          ),0)::bigint AS cs,
          COALESCE(SUM(pm.margin),0)::bigint AS diff
        FROM options o
        LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a = o.id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    ),
    base AS (
        SELECT s.oid, s.lbl, s.borda, c.cs AS copeland, c.diff AS differential,
               f.fv AS firstv, l.lv AS lastv,
               md5(p_poll_id::text || s.oid::text) AS seed,
               COUNT(*) OVER (PARTITION BY s.borda) AS tie_group_size
        FROM scored s JOIN firsts f ON f.oid=s.oid JOIN lasts l ON l.oid=s.oid JOIN cope c ON c.oid=s.oid
    ),
    twoway AS (
        SELECT b1.oid AS oid, b2.lbl AS other_lbl, pm.a_over_b, pm.b_over_a
        FROM base b1
        JOIN base b2 ON b2.borda=b1.borda AND b2.oid<>b1.oid AND b1.tie_group_size=2
        JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=b1.oid AND pm.option_b=b2.oid
    ),
    ordered AS (
        SELECT base.*, tw.other_lbl, tw.a_over_b, tw.b_over_a,
            ROW_NUMBER() OVER (
                ORDER BY base.borda DESC,
                    CASE WHEN tw.oid IS NOT NULL THEN (tw.b_over_a - tw.a_over_b) ELSE 0 END ASC,
                    base.copeland DESC, base.differential DESC,
                    base.firstv DESC, base.lastv ASC, base.seed
            ) AS strict_pos,
            RANK() OVER (ORDER BY base.borda DESC) AS display_pos
        FROM base LEFT JOIN twoway tw ON tw.oid = base.oid
    )
    SELECT
        display_pos::bigint AS rank_position, oid, lbl, borda,
        copeland, differential, firstv, lastv,
        CASE WHEN tie_group_size=1 THEN 'score'
             WHEN a_over_b IS NOT NULL AND a_over_b<>b_over_a THEN 'direct_h2h'
             ELSE 'chain' END AS decided_by,
        CASE WHEN a_over_b IS NOT NULL AND a_over_b>b_over_a
             THEN 'beat '||other_lbl||' directly '||a_over_b||'-'||b_over_a ELSE NULL END AS tiebreak_note,
        (strict_pos <= (SELECT seats FROM ss)) AS is_winner
    FROM ordered ORDER BY strict_pos;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_mwbu(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text, bucklin_total bigint, prev_bucklin_total bigint, crossed_round integer, copeland_score bigint, first_votes bigint, borda_score bigint, last_votes bigint, is_winner boolean, decided_by text, tiebreak_note text)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$ SELECT * FROM tally_bucklin_core(p_poll_id, true); $function$
;
CREATE OR REPLACE FUNCTION public.tally_mwco(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text, is_winner boolean)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    SELECT
        r.rank_position,
        r.option_id,
        r.label,
        (r.rank_position <= (SELECT seat_count FROM polls WHERE id = p_poll_id)) AS is_winner
    FROM rp_ranking(p_poll_id) r
    ORDER BY r.rank_position;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_mwsb(p_poll_id uuid)
 RETURNS TABLE(round_num integer, option_id uuid, label text, cv numeric, event text, borda_score bigint, copeland_score bigint, first_votes bigint, last_votes bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_b numeric; v_s int; v_quota numeric;
    v_round int := 0;
    v_elected_count int := 0;
    v_continuing int;
    v_over int; v_pending int;
    v_xfer uuid; v_xcv numeric;
    v_loser uuid;
    v_cs numeric; v_ct numeric; v_cp numeric; v_cn numeric;
BEGIN
    SELECT COUNT(*) INTO v_b FROM ballots WHERE poll_id=p_poll_id;
    SELECT seat_count INTO v_s FROM polls WHERE id=p_poll_id;
    v_quota := ROUND(v_b/(v_s+1),6);

    CREATE TEMP TABLE _elected (oid uuid, elected_round int, pending boolean, pcv numeric) ON COMMIT DROP;
    CREATE TEMP TABLE _eliminated (oid uuid) ON COMMIT DROP;
    CREATE TEMP TABLE _rounds (round_num int, oid uuid, cv numeric, event text) ON COMMIT DROP;

    -- Ballot state: each ballot points at its current holder (rank position),
    -- carries a weight. Initialize to each ballot's rank-1 candidate.
    CREATE TEMP TABLE _bstate ON COMMIT DROP AS
    SELECT b.id AS ballot_id,
           (SELECT r.option_id FROM rankings r WHERE r.ballot_id=b.id ORDER BY r.rank LIMIT 1) AS holder_oid,
           (SELECT MIN(r.rank) FROM rankings r WHERE r.ballot_id=b.id) AS holder_rank,
           1.0::numeric AS weight
    FROM ballots b WHERE b.poll_id=p_poll_id;

    -- Static tiebreak signals: Copeland (3/1/0), Coombs (last-place), Borda.
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH depthq AS (
        SELECT COALESCE((config->>'max_depth')::int, candidate_count) AS dep
        FROM polls WHERE id=p_poll_id
    ),
    ranked_any AS (
        SELECT DISTINCT r.option_id AS oid FROM rankings r
        JOIN ballots bb ON bb.id=r.ballot_id WHERE bb.poll_id=p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(CASE WHEN pm.margin>0 THEN 3
                            WHEN pm.margin=0
                                 AND o.id IN (SELECT oid FROM ranked_any)
                                 AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                            ELSE 0 END),0)::bigint AS copeland
        FROM options o LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=o.id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    -- total candidate count for this poll (to detect fully-ranked ballots)
    ccount AS (
        SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id
    ),
    -- per-ballot: how many candidates it ranked (to detect fully-ranked)
    bcount AS (
        SELECT bb.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots bb JOIN rankings r ON r.ballot_id=bb.id
        WHERE bb.poll_id=p_poll_id GROUP BY bb.id
    ),
    coombs AS (
        -- Two-case static last-place, "unranked takes precedence":
        --   Case 1 (ballot has >=1 unranked candidate): each UNRANKED candidate
        --           gets a last-place point; the ranked-last candidate does NOT.
        --   Case 2 (ballot ranks ALL candidates): the single lowest-ranked gets it.
        SELECT o.id AS oid,
          -- Case 1: this candidate is unranked on a ballot that has unranked slots
          ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked < (SELECT n FROM ccount)          -- ballot not fully ranked
              AND NOT EXISTS (SELECT 1 FROM rankings r3
                              WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id) )
          +
          -- Case 2: this candidate is the lowest-ranked on a FULLY-ranked ballot
          ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked = (SELECT n FROM ccount)          -- ballot fully ranked
              AND EXISTS (SELECT 1 FROM rankings r2
                          WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                            AND r2.rank=bc.worst) )
          ::bigint AS lastv
        FROM options o WHERE o.poll_id=p_poll_id
    ),
    borda AS (
        SELECT o.id AS oid, COALESCE(SUM((SELECT dep FROM depthq)+1-r.rank),0)::bigint AS bpts
        FROM options o LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots bb ON bb.id=r.ballot_id AND bb.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    firsts AS (
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank=1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots bb ON bb.id=r.ballot_id AND bb.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    )
    SELECT o.id AS oid, c.copeland, cm.lastv, bo.bpts, f.fv AS firstv
    FROM options o JOIN cope c ON c.oid=o.id JOIN coombs cm ON cm.oid=o.id
    JOIN borda bo ON bo.oid=o.id JOIN firsts f ON f.oid=o.id
    WHERE o.poll_id=p_poll_id;

    LOOP
        v_round := v_round + 1;

        -- Count cv: sum weights by holder, EXCLUDING ballots held by elected
        -- candidates (they're bound/retained) and exhausted (holder null).
        CREATE TEMP TABLE _cv ON COMMIT DROP AS
        SELECT bs.holder_oid AS oid, ROUND(SUM(bs.weight),6) AS cv
        FROM _bstate bs
        WHERE bs.weight > 0 AND bs.holder_oid IS NOT NULL
          AND bs.holder_oid NOT IN (SELECT oid FROM _elected)
        GROUP BY bs.holder_oid;

        -- Record round cv for continuing candidates.
        INSERT INTO _rounds (round_num, oid, cv, event)
        SELECT v_round, o.id, COALESCE(cv.cv,0), NULL
        FROM options o LEFT JOIN _cv cv ON cv.oid=o.id
        WHERE o.poll_id=p_poll_id
          AND o.id NOT IN (SELECT oid FROM _eliminated)
          AND o.id NOT IN (SELECT oid FROM _elected);

        IF v_elected_count >= v_s THEN DROP TABLE _cv; EXIT; END IF;

        SELECT COUNT(*) INTO v_continuing
        FROM options o WHERE o.poll_id=p_poll_id
          AND o.id NOT IN (SELECT oid FROM _eliminated)
          AND o.id NOT IN (SELECT oid FROM _elected);

        -- Survive-elect.
        IF v_continuing <= (v_s - v_elected_count) THEN
            INSERT INTO _elected (oid, elected_round, pending, pcv)
            SELECT o.id, v_round, false, 0
            FROM options o WHERE o.poll_id=p_poll_id
              AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected);
            UPDATE _rounds SET event='elected'
            WHERE _rounds.round_num=v_round
              AND _rounds.oid IN (SELECT oid FROM _elected WHERE elected_round=v_round);
            DROP TABLE _cv; EXIT;
        END IF;

        -- Elect over quota (queue pending surplus).
        -- Cap at the number of seats remaining: if more candidates cross the
        -- quota than there are open seats, elect only the strongest
        -- (highest cv, then winner-direction tiebreak chain). This prevents
        -- electing more winners than seat_count when several cross together.
        SELECT COUNT(*) INTO v_over FROM _cv WHERE _cv.cv > v_quota;
        IF v_over > 0 THEN
            INSERT INTO _elected (oid, elected_round, pending, pcv)
            SELECT c.oid, v_round, true, c.cv
            FROM _cv c JOIN _sig s ON s.oid=c.oid
            WHERE c.cv > v_quota
            ORDER BY c.cv DESC,              -- most votes first
                     s.copeland DESC,        -- stronger Copeland
                     s.lastv ASC,            -- fewer last-place
                     s.bpts DESC,            -- higher Borda
                     md5(p_poll_id::text||c.oid::text)
            LIMIT (v_s - v_elected_count);   -- only as many as seats remain
            v_elected_count := v_elected_count
                + (SELECT COUNT(*) FROM _elected WHERE elected_round=v_round);
            UPDATE _rounds SET event='elected'
            WHERE _rounds.round_num=v_round
              AND _rounds.oid IN (SELECT oid FROM _elected WHERE elected_round=v_round);
            DROP TABLE _cv; CONTINUE;
        END IF;

        -- Transfer largest pending surplus.
        SELECT COUNT(*) INTO v_pending FROM _elected WHERE pending=true;
        IF v_pending > 0 THEN
            SELECT e.oid, e.pcv INTO v_xfer, v_xcv
            FROM _elected e JOIN _sig s ON s.oid=e.oid
            WHERE e.pending=true
            ORDER BY (e.pcv - v_quota) DESC,   -- largest surplus first
                     e.pcv DESC,               -- then higher cv
                     s.copeland DESC,          -- then stronger Copeland
                     s.lastv ASC,              -- fewer last-place
                     s.bpts DESC,              -- higher Borda
                     md5(p_poll_id::text||e.oid::text)
            LIMIT 1;
            UPDATE _elected SET pending=false WHERE oid=v_xfer;
            -- Mark this candidate's ELECTION-round row as elected+surplus
            -- (it has no current-round row, since it's already elected).
            UPDATE _rounds SET event='elected+surplus'
            WHERE _rounds.oid=v_xfer
              AND _rounds.round_num=(SELECT elected_round FROM _elected WHERE oid=v_xfer);

            -- Gregory surplus transfer of ballots currently held by v_xfer.
            -- next continuing pref (rank > holder_rank, not elim, not elected).
            CREATE TEMP TABLE _mv ON COMMIT DROP AS
            SELECT bs.ballot_id, bs.weight, bs.holder_rank,
                   (SELECT r2.rank FROM rankings r2
                    WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                      AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                      AND r2.option_id NOT IN (SELECT oid FROM _elected)
                    ORDER BY r2.rank LIMIT 1) AS next_rank,
                   (SELECT r2.option_id FROM rankings r2
                    WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                      AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                      AND r2.option_id NOT IN (SELECT oid FROM _elected)
                    ORDER BY r2.rank LIMIT 1) AS next_oid
            FROM _bstate bs
            WHERE bs.weight > 0 AND bs.holder_oid = v_xfer;

            v_cs := v_xcv - v_quota;
            SELECT COALESCE(SUM(weight),0) INTO v_ct FROM _mv WHERE next_oid IS NOT NULL;

            IF v_ct > 0 AND v_cs > 0 THEN
                v_cp := ROUND(v_ct / v_xcv, 6);
                v_cn := ROUND(v_cp * v_cs, 6);
                -- Transferable ballots: reweight to bt and advance holder to next.
                UPDATE _bstate bs
                SET weight = ROUND((m.weight / v_ct) * v_cn, 6),
                    holder_oid = m.next_oid,
                    holder_rank = m.next_rank
                FROM _mv m WHERE bs.ballot_id = m.ballot_id AND m.next_oid IS NOT NULL;
                -- Non-transferable: exhaust (weight 0), stay retained by v_xfer.
                UPDATE _bstate bs SET weight = 0
                FROM _mv m WHERE bs.ballot_id = m.ballot_id AND m.next_oid IS NULL;
            END IF;
            -- (if ct=0 or cs<=0: nothing moves; ballots stay retained by v_xfer)
            DROP TABLE _mv; DROP TABLE _cv; CONTINUE;
        END IF;

        -- BALDWIN elimination: eliminate the fewest (STATIC) Borda continuing
        -- candidate, using Baldwin IRV's tiebreak chain (no backward step --
        -- static Borda doesn't change round to round):
        --   fewest Borda -> [h2h loser] -> Copeland ASC -> first-place ASC
        --   -> Coombs (most last-place) DESC -> hash.
        SELECT pick.oid INTO v_loser FROM (
            SELECT o.id AS oid, s.bpts, s.copeland, s.firstv, s.lastv
            FROM options o JOIN _sig s ON s.oid=o.id
            WHERE o.poll_id=p_poll_id
              AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected)
        ) pick
        ORDER BY pick.bpts ASC,          -- fewest Borda eliminated
                 pick.copeland ASC,      -- lowest Copeland
                 pick.firstv ASC,        -- fewest first-place
                 pick.lastv DESC,        -- most last-place
                 md5(p_poll_id::text||pick.oid::text)
        LIMIT 1;

        -- Head-to-head override: if EXACTLY two candidates tie for fewest Borda,
        -- eliminate the direct pairwise loser.
        DECLARE
            v_tiecount int; a uuid; b uuid; ab bigint; ba bigint; v_lowb bigint;
        BEGIN
            SELECT MIN(s.bpts) INTO v_lowb
            FROM options o JOIN _sig s ON s.oid=o.id
            WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected);
            SELECT COUNT(*) INTO v_tiecount
            FROM options o JOIN _sig s ON s.oid=o.id
            WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected) AND s.bpts=v_lowb;
            IF v_tiecount = 2 THEN
                SELECT p.a_id, p.b_id INTO a,b FROM (
                    SELECT (array_agg(o.id ORDER BY o.id::text))[1] AS a_id,
                           (array_agg(o.id ORDER BY o.id::text))[2] AS b_id
                    FROM options o JOIN _sig s ON s.oid=o.id
                    WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _eliminated)
                      AND o.id NOT IN (SELECT oid FROM _elected) AND s.bpts=v_lowb
                ) p;
                SELECT pm.a_over_b, pm.b_over_a INTO ab,ba
                FROM pairwise_matrix(p_poll_id) pm WHERE pm.option_a=a AND pm.option_b=b;
                IF ab > ba THEN v_loser := b;
                ELSIF ba > ab THEN v_loser := a;
                END IF;
            END IF;
        END;

        UPDATE _rounds SET event='eliminated'
        WHERE _rounds.round_num=v_round AND _rounds.oid=v_loser;
        INSERT INTO _eliminated VALUES (v_loser);

        -- Elimination transfer: ballots held by loser advance at FULL weight
        -- to next continuing pref.
        UPDATE _bstate bs
        SET holder_oid = (SELECT r2.option_id FROM rankings r2
                          WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                            AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                            AND r2.option_id NOT IN (SELECT oid FROM _elected)
                          ORDER BY r2.rank LIMIT 1),
            holder_rank = (SELECT r2.rank FROM rankings r2
                          WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                            AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                            AND r2.option_id NOT IN (SELECT oid FROM _elected)
                          ORDER BY r2.rank LIMIT 1)
        WHERE bs.holder_oid = v_loser AND bs.weight > 0;

        DROP TABLE _cv;
    END LOOP;

    DROP TABLE IF EXISTS _cv;

    RETURN QUERY
    SELECT rd.round_num, rd.oid, o.label, rd.cv, rd.event,
           sg.bpts, sg.copeland, sg.firstv, sg.lastv
    FROM _rounds rd
    JOIN options o ON o.id=rd.oid
    JOIN _sig sg ON sg.oid=rd.oid
    ORDER BY rd.round_num, rd.cv DESC, o.label;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_mwsc(p_poll_id uuid)
 RETURNS TABLE(round_num integer, option_id uuid, label text, cv numeric, event text, round_lastplace bigint, copeland_score bigint, first_votes bigint, borda_score bigint, prior_lastplace bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_b numeric; v_s int; v_quota numeric;
    v_round int := 0;
    v_elected_count int := 0;
    v_continuing int;
    v_over int; v_pending int;
    v_xfer uuid; v_xcv numeric;
    v_loser uuid;
    v_cs numeric; v_ct numeric; v_cp numeric; v_cn numeric;
    v_prescreen boolean;   -- Coombs pre-screen: most-disliked crosser must be cut first
BEGIN
    SELECT COUNT(*) INTO v_b FROM ballots WHERE poll_id=p_poll_id;
    SELECT seat_count INTO v_s FROM polls WHERE id=p_poll_id;
    v_quota := ROUND(v_b/(v_s+1),6);

    CREATE TEMP TABLE _elected (oid uuid, elected_round int, pending boolean, pcv numeric) ON COMMIT DROP;
    CREATE TEMP TABLE _eliminated (oid uuid) ON COMMIT DROP;
    CREATE TEMP TABLE _rounds (round_num int, oid uuid, cv numeric, event text, cv_lp bigint) ON COMMIT DROP;

    -- Ballot state: each ballot points at its current holder (rank position),
    -- carries a weight. Initialize to each ballot's rank-1 candidate.
    CREATE TEMP TABLE _bstate ON COMMIT DROP AS
    SELECT b.id AS ballot_id,
           (SELECT r.option_id FROM rankings r WHERE r.ballot_id=b.id ORDER BY r.rank LIMIT 1) AS holder_oid,
           (SELECT MIN(r.rank) FROM rankings r WHERE r.ballot_id=b.id) AS holder_rank,
           1.0::numeric AS weight
    FROM ballots b WHERE b.poll_id=p_poll_id;

    -- Static tiebreak signals: Copeland (3/1/0), Coombs (last-place), Borda.
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH depthq AS (
        SELECT COALESCE((config->>'max_depth')::int, candidate_count) AS dep
        FROM polls WHERE id=p_poll_id
    ),
    ranked_any AS (
        SELECT DISTINCT r.option_id AS oid FROM rankings r
        JOIN ballots bb ON bb.id=r.ballot_id WHERE bb.poll_id=p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(CASE WHEN pm.margin>0 THEN 3
                            WHEN pm.margin=0
                                 AND o.id IN (SELECT oid FROM ranked_any)
                                 AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                            ELSE 0 END),0)::bigint AS copeland
        FROM options o LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=o.id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    -- total candidate count for this poll (to detect fully-ranked ballots)
    ccount AS (
        SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id
    ),
    -- per-ballot: how many candidates it ranked (to detect fully-ranked)
    bcount AS (
        SELECT bb.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots bb JOIN rankings r ON r.ballot_id=bb.id
        WHERE bb.poll_id=p_poll_id GROUP BY bb.id
    ),
    coombs AS (
        -- Two-case static last-place, "unranked takes precedence":
        --   Case 1 (ballot has >=1 unranked candidate): each UNRANKED candidate
        --           gets a last-place point; the ranked-last candidate does NOT.
        --   Case 2 (ballot ranks ALL candidates): the single lowest-ranked gets it.
        SELECT o.id AS oid,
          -- Case 1: this candidate is unranked on a ballot that has unranked slots
          ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked < (SELECT n FROM ccount)          -- ballot not fully ranked
              AND NOT EXISTS (SELECT 1 FROM rankings r3
                              WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id) )
          +
          -- Case 2: this candidate is the lowest-ranked on a FULLY-ranked ballot
          ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked = (SELECT n FROM ccount)          -- ballot fully ranked
              AND EXISTS (SELECT 1 FROM rankings r2
                          WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                            AND r2.rank=bc.worst) )
          ::bigint AS lastv
        FROM options o WHERE o.poll_id=p_poll_id
    ),
    borda AS (
        SELECT o.id AS oid, COALESCE(SUM((SELECT dep FROM depthq)+1-r.rank),0)::bigint AS bpts
        FROM options o LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots bb ON bb.id=r.ballot_id AND bb.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    firsts AS (
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank=1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots bb ON bb.id=r.ballot_id AND bb.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    )
    SELECT o.id AS oid, c.copeland, cm.lastv, bo.bpts, f.fv AS firstv
    FROM options o JOIN cope c ON c.oid=o.id JOIN coombs cm ON cm.oid=o.id
    JOIN borda bo ON bo.oid=o.id JOIN firsts f ON f.oid=o.id
    WHERE o.poll_id=p_poll_id;

    LOOP
        v_round := v_round + 1;

        -- Count cv: sum weights by holder, EXCLUDING ballots held by elected
        -- candidates (they're bound/retained) and exhausted (holder null).
        CREATE TEMP TABLE _cv ON COMMIT DROP AS
        SELECT bs.holder_oid AS oid, ROUND(SUM(bs.weight),6) AS cv
        FROM _bstate bs
        WHERE bs.weight > 0 AND bs.holder_oid IS NOT NULL
          AND bs.holder_oid NOT IN (SELECT oid FROM _elected)
        GROUP BY bs.holder_oid;

        -- Record round cv for continuing candidates.
        INSERT INTO _rounds (round_num, oid, cv, event, cv_lp)
        SELECT v_round, o.id, COALESCE(cv.cv,0), NULL, NULL
        FROM options o LEFT JOIN _cv cv ON cv.oid=o.id
        WHERE o.poll_id=p_poll_id
          AND o.id NOT IN (SELECT oid FROM _eliminated)
          AND o.id NOT IN (SELECT oid FROM _elected);

        IF v_elected_count >= v_s THEN DROP TABLE _cv; EXIT; END IF;

        SELECT COUNT(*) INTO v_continuing
        FROM options o WHERE o.poll_id=p_poll_id
          AND o.id NOT IN (SELECT oid FROM _eliminated)
          AND o.id NOT IN (SELECT oid FROM _elected);

        -- Survive-elect.
        IF v_continuing <= (v_s - v_elected_count) THEN
            INSERT INTO _elected (oid, elected_round, pending, pcv)
            SELECT o.id, v_round, false, 0
            FROM options o WHERE o.poll_id=p_poll_id
              AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected);
            UPDATE _rounds SET event='elected'
            WHERE _rounds.round_num=v_round
              AND _rounds.oid IN (SELECT oid FROM _elected WHERE elected_round=v_round);
            DROP TABLE _cv; EXIT;
        END IF;

        -- COOMBS PRE-SCREEN: before electing any quota-crossers, check whether
        -- the round's MOST-DISLIKED continuing candidate is itself over quota.
        -- If so, Coombs removes it FIRST (it must not be seated on a quota-sized
        -- faction), so we skip election this round and fall through to the
        -- elimination block, which recomputes last-place and cuts the most-
        -- disliked candidate via the standard elimination transfer. When the
        -- most-disliked candidate is NOT a quota-crosser, election proceeds
        -- normally and the bottom candidate is removed through the usual path.
        v_prescreen := false;
        IF EXISTS (SELECT 1 FROM _cv WHERE _cv.cv > v_quota) THEN
            -- per-round last-place over continuing candidates (two-case, unweighted)
            CREATE TEMP TABLE _lp_pre ON COMMIT DROP AS
            WITH cont AS (
                SELECT o.id AS oid FROM options o
                WHERE o.poll_id=p_poll_id
                  AND o.id NOT IN (SELECT oid FROM _eliminated)
                  AND o.id NOT IN (SELECT oid FROM _elected)
            ),
            ncont AS ( SELECT COUNT(*) AS n FROM cont ),
            bcont AS (
                SELECT b.id AS ballot_id,
                       COUNT(*) FILTER (WHERE r.option_id IN (SELECT oid FROM cont)) AS nrankedcont,
                       MAX(r.rank) FILTER (WHERE r.option_id IN (SELECT oid FROM cont)) AS worstcont
                FROM ballots b JOIN rankings r ON r.ballot_id=b.id
                WHERE b.poll_id=p_poll_id GROUP BY b.id
            )
            SELECT c.oid,
              ( SELECT COUNT(*) FROM bcont bc
                WHERE bc.nrankedcont < (SELECT n FROM ncont)
                  AND NOT EXISTS (SELECT 1 FROM rankings r3
                                  WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=c.oid) )
              +
              ( SELECT COUNT(*) FROM bcont bc
                WHERE bc.nrankedcont = (SELECT n FROM ncont)
                  AND EXISTS (SELECT 1 FROM rankings r2
                              WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=c.oid
                                AND r2.rank=bc.worstcont) )
              ::bigint AS lastplace
            FROM cont c;

            -- Is the most-disliked continuing candidate (max last-place) itself
            -- over quota? If yes, pre-screen it out before electing.
            SELECT EXISTS (
                SELECT 1 FROM _lp_pre lp
                JOIN _cv cv ON cv.oid = lp.oid
                WHERE lp.lastplace = (SELECT MAX(lastplace) FROM _lp_pre)
                  AND cv.cv > v_quota
            ) INTO v_prescreen;
            DROP TABLE _lp_pre;
        END IF;

        -- Elect over quota (queue pending surplus) -- SKIPPED when a disliked
        -- quota-crosser must be pre-screened out first.
        -- Cap at the number of seats remaining: if more candidates cross the
        -- quota than there are open seats, elect only the strongest
        -- (highest cv, then winner-direction tiebreak chain). This prevents
        -- electing more winners than seat_count when several cross together.
        SELECT COUNT(*) INTO v_over FROM _cv WHERE _cv.cv > v_quota;
        IF v_over > 0 AND NOT v_prescreen THEN
            INSERT INTO _elected (oid, elected_round, pending, pcv)
            SELECT c.oid, v_round, true, c.cv
            FROM _cv c JOIN _sig s ON s.oid=c.oid
            WHERE c.cv > v_quota
            ORDER BY c.cv DESC,              -- most votes first
                     s.copeland DESC,        -- stronger Copeland
                     s.lastv ASC,            -- fewer last-place
                     s.bpts DESC,            -- higher Borda
                     md5(p_poll_id::text||c.oid::text)
            LIMIT (v_s - v_elected_count);   -- only as many as seats remain
            v_elected_count := v_elected_count
                + (SELECT COUNT(*) FROM _elected WHERE elected_round=v_round);
            UPDATE _rounds SET event='elected'
            WHERE _rounds.round_num=v_round
              AND _rounds.oid IN (SELECT oid FROM _elected WHERE elected_round=v_round);
            DROP TABLE _cv; CONTINUE;
        END IF;

        -- Transfer largest pending surplus.
        SELECT COUNT(*) INTO v_pending FROM _elected WHERE pending=true;
        IF v_pending > 0 THEN
            SELECT e.oid, e.pcv INTO v_xfer, v_xcv
            FROM _elected e JOIN _sig s ON s.oid=e.oid
            WHERE e.pending=true
            ORDER BY (e.pcv - v_quota) DESC,   -- largest surplus first
                     e.pcv DESC,               -- then higher cv
                     s.copeland DESC,          -- then stronger Copeland
                     s.lastv ASC,              -- fewer last-place
                     s.bpts DESC,              -- higher Borda
                     md5(p_poll_id::text||e.oid::text)
            LIMIT 1;
            UPDATE _elected SET pending=false WHERE oid=v_xfer;
            -- Mark this candidate's ELECTION-round row as elected+surplus
            -- (it has no current-round row, since it's already elected).
            UPDATE _rounds SET event='elected+surplus'
            WHERE _rounds.oid=v_xfer
              AND _rounds.round_num=(SELECT elected_round FROM _elected WHERE oid=v_xfer);

            -- Gregory surplus transfer of ballots currently held by v_xfer.
            -- next continuing pref (rank > holder_rank, not elim, not elected).
            CREATE TEMP TABLE _mv ON COMMIT DROP AS
            SELECT bs.ballot_id, bs.weight, bs.holder_rank,
                   (SELECT r2.rank FROM rankings r2
                    WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                      AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                      AND r2.option_id NOT IN (SELECT oid FROM _elected)
                    ORDER BY r2.rank LIMIT 1) AS next_rank,
                   (SELECT r2.option_id FROM rankings r2
                    WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                      AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                      AND r2.option_id NOT IN (SELECT oid FROM _elected)
                    ORDER BY r2.rank LIMIT 1) AS next_oid
            FROM _bstate bs
            WHERE bs.weight > 0 AND bs.holder_oid = v_xfer;

            v_cs := v_xcv - v_quota;
            SELECT COALESCE(SUM(weight),0) INTO v_ct FROM _mv WHERE next_oid IS NOT NULL;

            IF v_ct > 0 AND v_cs > 0 THEN
                v_cp := ROUND(v_ct / v_xcv, 6);
                v_cn := ROUND(v_cp * v_cs, 6);
                -- Transferable ballots: reweight to bt and advance holder to next.
                UPDATE _bstate bs
                SET weight = ROUND((m.weight / v_ct) * v_cn, 6),
                    holder_oid = m.next_oid,
                    holder_rank = m.next_rank
                FROM _mv m WHERE bs.ballot_id = m.ballot_id AND m.next_oid IS NOT NULL;
                -- Non-transferable: exhaust (weight 0), stay retained by v_xfer.
                UPDATE _bstate bs SET weight = 0
                FROM _mv m WHERE bs.ballot_id = m.ballot_id AND m.next_oid IS NULL;
            END IF;
            -- (if ct=0 or cs<=0: nothing moves; ballots stay retained by v_xfer)
            DROP TABLE _mv; DROP TABLE _cv; CONTINUE;
        END IF;

        -- COOMBS elimination: compute per-round LAST-PLACE (two-case, unweighted,
        -- over CONTINUING candidates = not elected, not eliminated), then
        -- eliminate the MOST last-place candidate using SWIC's tiebreak chain.
        --
        -- Per-round last-place (two-case, unweighted per-voter):
        --   Case 1: on a ballot with >=1 unranked CONTINUING candidate, each
        --           such unranked continuing candidate gets a point.
        --   Case 2: else (all continuing candidates on this ballot are ranked),
        --           the lowest-ranked CONTINUING candidate on the ballot gets it.
        CREATE TEMP TABLE _lp ON COMMIT DROP AS
        WITH cont AS (
            SELECT o.id AS oid FROM options o
            WHERE o.poll_id=p_poll_id
              AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected)
        ),
        ncont AS ( SELECT COUNT(*) AS n FROM cont ),
        -- per ballot: how many CONTINUING candidates it ranks
        bcont AS (
            SELECT b.id AS ballot_id,
                   COUNT(*) FILTER (WHERE r.option_id IN (SELECT oid FROM cont)) AS nrankedcont,
                   MAX(r.rank) FILTER (WHERE r.option_id IN (SELECT oid FROM cont)) AS worstcont
            FROM ballots b JOIN rankings r ON r.ballot_id=b.id
            WHERE b.poll_id=p_poll_id GROUP BY b.id
        )
        SELECT c.oid,
          -- Case 1: c is a continuing candidate UNRANKED on a ballot that has
          -- at least one unranked continuing candidate (nrankedcont < n).
          ( SELECT COUNT(*) FROM bcont bc
            WHERE bc.nrankedcont < (SELECT n FROM ncont)
              AND NOT EXISTS (SELECT 1 FROM rankings r3
                              WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=c.oid) )
          +
          -- Case 2: c is the lowest-ranked CONTINUING candidate on a ballot
          -- where all continuing candidates are ranked (nrankedcont = n).
          ( SELECT COUNT(*) FROM bcont bc
            WHERE bc.nrankedcont = (SELECT n FROM ncont)
              AND EXISTS (SELECT 1 FROM rankings r2
                          WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=c.oid
                            AND r2.rank=bc.worstcont) )
          ::bigint AS lastplace
        FROM cont c;

        -- Store this round's last-place counts for the backward tiebreak.
        UPDATE _rounds SET cv_lp = lp.lastplace
        FROM _lp lp
        WHERE _rounds.round_num=v_round AND _rounds.oid=lp.oid;

        -- Select MOST last-place, SWIC chain (eliminate the most-disliked):
        --   most last-place -> backward(higher prior last-place) -> [h2h loser]
        --   -> Copeland ASC -> first-place ASC -> Borda ASC -> hash.
        SELECT pick.oid INTO v_loser FROM (
            SELECT lp.oid, lp.lastplace,
                   COALESCE((SELECT pr.cv_lp FROM _rounds pr
                             WHERE pr.oid=lp.oid AND pr.round_num=v_round-1), -1) AS prior_lp,
                   s.copeland, s.firstv, s.bpts
            FROM _lp lp JOIN _sig s ON s.oid=lp.oid
        ) pick
        ORDER BY pick.lastplace DESC,     -- most last-place eliminated
                 pick.prior_lp DESC,      -- backward: more last-place last round
                 pick.copeland ASC,       -- lowest Copeland
                 pick.firstv ASC,         -- fewest first-place
                 pick.bpts ASC,           -- fewest Borda
                 md5(p_poll_id::text||pick.oid::text)
        LIMIT 1;

        -- Head-to-head override: if EXACTLY two candidates tie for MOST last-place
        -- AND same prior-round last-place, eliminate the direct pairwise loser.
        DECLARE
            v_tiecount int; a uuid; b uuid; ab bigint; ba bigint; v_most bigint;
        BEGIN
            SELECT MAX(lastplace) INTO v_most FROM _lp;
            SELECT COUNT(*) INTO v_tiecount FROM _lp lp
            WHERE lp.lastplace=v_most
              AND COALESCE((SELECT pr.cv_lp FROM _rounds pr WHERE pr.oid=lp.oid AND pr.round_num=v_round-1),-1)
                  = COALESCE((SELECT pr.cv_lp FROM _rounds pr WHERE pr.oid=v_loser AND pr.round_num=v_round-1),-1);
            IF v_tiecount = 2 THEN
                SELECT p.a_id, p.b_id INTO a,b FROM (
                    SELECT (array_agg(lp.oid ORDER BY lp.oid::text))[1] AS a_id,
                           (array_agg(lp.oid ORDER BY lp.oid::text))[2] AS b_id
                    FROM _lp lp
                    WHERE lp.lastplace=v_most
                      AND COALESCE((SELECT pr.cv_lp FROM _rounds pr WHERE pr.oid=lp.oid AND pr.round_num=v_round-1),-1)
                          = COALESCE((SELECT pr.cv_lp FROM _rounds pr WHERE pr.oid=v_loser AND pr.round_num=v_round-1),-1)
                ) p;
                SELECT pm.a_over_b, pm.b_over_a INTO ab,ba
                FROM pairwise_matrix(p_poll_id) pm WHERE pm.option_a=a AND pm.option_b=b;
                -- eliminate the h2h LOSER (the one the other beats)
                IF ab > ba THEN v_loser := b;
                ELSIF ba > ab THEN v_loser := a;
                END IF;
            END IF;
        END;

        DROP TABLE _lp;

        UPDATE _rounds SET event='eliminated'
        WHERE _rounds.round_num=v_round AND _rounds.oid=v_loser;
        INSERT INTO _eliminated VALUES (v_loser);

        -- Elimination transfer: ballots held by loser advance at FULL weight
        -- to next continuing pref.
        UPDATE _bstate bs
        SET holder_oid = (SELECT r2.option_id FROM rankings r2
                          WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                            AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                            AND r2.option_id NOT IN (SELECT oid FROM _elected)
                          ORDER BY r2.rank LIMIT 1),
            holder_rank = (SELECT r2.rank FROM rankings r2
                          WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                            AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                            AND r2.option_id NOT IN (SELECT oid FROM _elected)
                          ORDER BY r2.rank LIMIT 1)
        WHERE bs.holder_oid = v_loser AND bs.weight > 0;

        DROP TABLE _cv;
    END LOOP;

    DROP TABLE IF EXISTS _cv;

    RETURN QUERY
    SELECT rd.round_num, rd.oid, o.label, rd.cv, rd.event,
           rd.cv_lp AS round_lastplace,
           sg.copeland, sg.firstv, sg.bpts,
           (SELECT pr.cv_lp FROM _rounds pr
            WHERE pr.oid=rd.oid AND pr.round_num=rd.round_num-1) AS prior_lastplace
    FROM _rounds rd
    JOIN options o ON o.id=rd.oid
    JOIN _sig sg ON sg.oid=rd.oid
    ORDER BY rd.round_num, rd.cv_lp DESC NULLS LAST, o.label;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_mwst(p_poll_id uuid)
 RETURNS TABLE(round_num integer, option_id uuid, label text, cv numeric, event text, copeland_score bigint, last_votes bigint, borda_score bigint, prior_cv numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_b numeric; v_s int; v_quota numeric;
    v_round int := 0;
    v_elected_count int := 0;
    v_continuing int;
    v_over int; v_pending int;
    v_xfer uuid; v_xcv numeric;
    v_loser uuid;
    v_cs numeric; v_ct numeric; v_cp numeric; v_cn numeric;
BEGIN
    SELECT COUNT(*) INTO v_b FROM ballots WHERE poll_id=p_poll_id;
    SELECT seat_count INTO v_s FROM polls WHERE id=p_poll_id;
    v_quota := ROUND(v_b/(v_s+1),6);

    CREATE TEMP TABLE _elected (oid uuid, elected_round int, pending boolean, pcv numeric) ON COMMIT DROP;
    CREATE TEMP TABLE _eliminated (oid uuid) ON COMMIT DROP;
    CREATE TEMP TABLE _rounds (round_num int, oid uuid, cv numeric, event text) ON COMMIT DROP;

    -- Ballot state: each ballot points at its current holder (rank position),
    -- carries a weight. Initialize to each ballot's rank-1 candidate.
    CREATE TEMP TABLE _bstate ON COMMIT DROP AS
    SELECT b.id AS ballot_id,
           (SELECT r.option_id FROM rankings r WHERE r.ballot_id=b.id ORDER BY r.rank LIMIT 1) AS holder_oid,
           (SELECT MIN(r.rank) FROM rankings r WHERE r.ballot_id=b.id) AS holder_rank,
           1.0::numeric AS weight
    FROM ballots b WHERE b.poll_id=p_poll_id;

    -- Static tiebreak signals: Copeland (3/1/0), Coombs (last-place), Borda.
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH depthq AS (
        SELECT COALESCE((config->>'max_depth')::int, candidate_count) AS dep
        FROM polls WHERE id=p_poll_id
    ),
    ranked_any AS (
        SELECT DISTINCT r.option_id AS oid FROM rankings r
        JOIN ballots bb ON bb.id=r.ballot_id WHERE bb.poll_id=p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(CASE WHEN pm.margin>0 THEN 3
                            WHEN pm.margin=0
                                 AND o.id IN (SELECT oid FROM ranked_any)
                                 AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                            ELSE 0 END),0)::bigint AS copeland
        FROM options o LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=o.id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    -- total candidate count for this poll (to detect fully-ranked ballots)
    ccount AS (
        SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id
    ),
    -- per-ballot: how many candidates it ranked (to detect fully-ranked)
    bcount AS (
        SELECT bb.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots bb JOIN rankings r ON r.ballot_id=bb.id
        WHERE bb.poll_id=p_poll_id GROUP BY bb.id
    ),
    coombs AS (
        -- Two-case static last-place, "unranked takes precedence":
        --   Case 1 (ballot has >=1 unranked candidate): each UNRANKED candidate
        --           gets a last-place point; the ranked-last candidate does NOT.
        --   Case 2 (ballot ranks ALL candidates): the single lowest-ranked gets it.
        SELECT o.id AS oid,
          -- Case 1: this candidate is unranked on a ballot that has unranked slots
          ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked < (SELECT n FROM ccount)          -- ballot not fully ranked
              AND NOT EXISTS (SELECT 1 FROM rankings r3
                              WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id) )
          +
          -- Case 2: this candidate is the lowest-ranked on a FULLY-ranked ballot
          ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked = (SELECT n FROM ccount)          -- ballot fully ranked
              AND EXISTS (SELECT 1 FROM rankings r2
                          WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                            AND r2.rank=bc.worst) )
          ::bigint AS lastv
        FROM options o WHERE o.poll_id=p_poll_id
    ),
    borda AS (
        SELECT o.id AS oid, COALESCE(SUM((SELECT dep FROM depthq)+1-r.rank),0)::bigint AS bpts
        FROM options o LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots bb ON bb.id=r.ballot_id AND bb.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    )
    SELECT o.id AS oid, c.copeland, cm.lastv, bo.bpts
    FROM options o JOIN cope c ON c.oid=o.id JOIN coombs cm ON cm.oid=o.id
    JOIN borda bo ON bo.oid=o.id WHERE o.poll_id=p_poll_id;

    LOOP
        v_round := v_round + 1;

        -- Count cv: sum weights by holder, EXCLUDING ballots held by elected
        -- candidates (they're bound/retained) and exhausted (holder null).
        CREATE TEMP TABLE _cv ON COMMIT DROP AS
        SELECT bs.holder_oid AS oid, ROUND(SUM(bs.weight),6) AS cv
        FROM _bstate bs
        WHERE bs.weight > 0 AND bs.holder_oid IS NOT NULL
          AND bs.holder_oid NOT IN (SELECT oid FROM _elected)
        GROUP BY bs.holder_oid;

        -- Record round cv for continuing candidates.
        INSERT INTO _rounds (round_num, oid, cv, event)
        SELECT v_round, o.id, COALESCE(cv.cv,0), NULL
        FROM options o LEFT JOIN _cv cv ON cv.oid=o.id
        WHERE o.poll_id=p_poll_id
          AND o.id NOT IN (SELECT oid FROM _eliminated)
          AND o.id NOT IN (SELECT oid FROM _elected);

        IF v_elected_count >= v_s THEN DROP TABLE _cv; EXIT; END IF;

        SELECT COUNT(*) INTO v_continuing
        FROM options o WHERE o.poll_id=p_poll_id
          AND o.id NOT IN (SELECT oid FROM _eliminated)
          AND o.id NOT IN (SELECT oid FROM _elected);

        -- Survive-elect.
        IF v_continuing <= (v_s - v_elected_count) THEN
            INSERT INTO _elected (oid, elected_round, pending, pcv)
            SELECT o.id, v_round, false, 0
            FROM options o WHERE o.poll_id=p_poll_id
              AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected);
            UPDATE _rounds SET event='elected'
            WHERE _rounds.round_num=v_round
              AND _rounds.oid IN (SELECT oid FROM _elected WHERE elected_round=v_round);
            DROP TABLE _cv; EXIT;
        END IF;

        -- Elect over quota (queue pending surplus).
        -- Cap at the number of seats remaining: if more candidates cross the
        -- quota than there are open seats, elect only the strongest
        -- (highest cv, then winner-direction tiebreak chain). This prevents
        -- electing more winners than seat_count when several cross together.
        SELECT COUNT(*) INTO v_over FROM _cv WHERE _cv.cv > v_quota;
        IF v_over > 0 THEN
            INSERT INTO _elected (oid, elected_round, pending, pcv)
            SELECT c.oid, v_round, true, c.cv
            FROM _cv c JOIN _sig s ON s.oid=c.oid
            WHERE c.cv > v_quota
            ORDER BY c.cv DESC,              -- most votes first
                     s.copeland DESC,        -- stronger Copeland
                     s.lastv ASC,            -- fewer last-place
                     s.bpts DESC,            -- higher Borda
                     md5(p_poll_id::text||c.oid::text)
            LIMIT (v_s - v_elected_count);   -- only as many as seats remain
            v_elected_count := v_elected_count
                + (SELECT COUNT(*) FROM _elected WHERE elected_round=v_round);
            UPDATE _rounds SET event='elected'
            WHERE _rounds.round_num=v_round
              AND _rounds.oid IN (SELECT oid FROM _elected WHERE elected_round=v_round);
            DROP TABLE _cv; CONTINUE;
        END IF;

        -- Transfer largest pending surplus.
        SELECT COUNT(*) INTO v_pending FROM _elected WHERE pending=true;
        IF v_pending > 0 THEN
            SELECT e.oid, e.pcv INTO v_xfer, v_xcv
            FROM _elected e JOIN _sig s ON s.oid=e.oid
            WHERE e.pending=true
            ORDER BY (e.pcv - v_quota) DESC,   -- largest surplus first
                     e.pcv DESC,               -- then higher cv
                     s.copeland DESC,          -- then stronger Copeland
                     s.lastv ASC,              -- fewer last-place
                     s.bpts DESC,              -- higher Borda
                     md5(p_poll_id::text||e.oid::text)
            LIMIT 1;
            UPDATE _elected SET pending=false WHERE oid=v_xfer;
            -- Mark this candidate's ELECTION-round row as elected+surplus
            -- (it has no current-round row, since it's already elected).
            UPDATE _rounds SET event='elected+surplus'
            WHERE _rounds.oid=v_xfer
              AND _rounds.round_num=(SELECT elected_round FROM _elected WHERE oid=v_xfer);

            -- Gregory surplus transfer of ballots currently held by v_xfer.
            -- next continuing pref (rank > holder_rank, not elim, not elected).
            CREATE TEMP TABLE _mv ON COMMIT DROP AS
            SELECT bs.ballot_id, bs.weight, bs.holder_rank,
                   (SELECT r2.rank FROM rankings r2
                    WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                      AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                      AND r2.option_id NOT IN (SELECT oid FROM _elected)
                    ORDER BY r2.rank LIMIT 1) AS next_rank,
                   (SELECT r2.option_id FROM rankings r2
                    WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                      AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                      AND r2.option_id NOT IN (SELECT oid FROM _elected)
                    ORDER BY r2.rank LIMIT 1) AS next_oid
            FROM _bstate bs
            WHERE bs.weight > 0 AND bs.holder_oid = v_xfer;

            v_cs := v_xcv - v_quota;
            SELECT COALESCE(SUM(weight),0) INTO v_ct FROM _mv WHERE next_oid IS NOT NULL;

            IF v_ct > 0 AND v_cs > 0 THEN
                v_cp := ROUND(v_ct / v_xcv, 6);
                v_cn := ROUND(v_cp * v_cs, 6);
                -- Transferable ballots: reweight to bt and advance holder to next.
                UPDATE _bstate bs
                SET weight = ROUND((m.weight / v_ct) * v_cn, 6),
                    holder_oid = m.next_oid,
                    holder_rank = m.next_rank
                FROM _mv m WHERE bs.ballot_id = m.ballot_id AND m.next_oid IS NOT NULL;
                -- Non-transferable: exhaust (weight 0), stay retained by v_xfer.
                UPDATE _bstate bs SET weight = 0
                FROM _mv m WHERE bs.ballot_id = m.ballot_id AND m.next_oid IS NULL;
            END IF;
            -- (if ct=0 or cs<=0: nothing moves; ballots stay retained by v_xfer)
            DROP TABLE _mv; DROP TABLE _cv; CONTINUE;
        END IF;

        -- ROUND 1 ONLY: batch-eliminate all zero-cv candidates at once.
        -- Safe because zero-cv candidates hold no ballots -> inert (no transfers,
        -- no effect on others). Traditional STV only (Coombs/Baldwin do not batch).
        IF v_round = 1 THEN
            DECLARE v_zeros int;
            BEGIN
                SELECT COUNT(*) INTO v_zeros
                FROM options o
                WHERE o.poll_id=p_poll_id
                  AND o.id NOT IN (SELECT oid FROM _eliminated)
                  AND o.id NOT IN (SELECT oid FROM _elected)
                  AND o.id NOT IN (SELECT oid FROM _cv);   -- not in _cv => zero cv
                IF v_zeros > 0 THEN
                    UPDATE _rounds SET event='batch_eliminated'
                    WHERE _rounds.round_num=v_round
                      AND _rounds.oid IN (
                          SELECT o.id FROM options o
                          WHERE o.poll_id=p_poll_id
                            AND o.id NOT IN (SELECT oid FROM _eliminated)
                            AND o.id NOT IN (SELECT oid FROM _elected)
                            AND o.id NOT IN (SELECT oid FROM _cv));
                    INSERT INTO _eliminated
                        SELECT o.id FROM options o
                        WHERE o.poll_id=p_poll_id
                          AND o.id NOT IN (SELECT oid FROM _eliminated)
                          AND o.id NOT IN (SELECT oid FROM _elected)
                          AND o.id NOT IN (SELECT oid FROM _cv);
                    DROP TABLE _cv;
                    CONTINUE;   -- restart loop; zero-cv candidates gone
                END IF;
            END;
        END IF;

        -- Eliminate lowest cv, using the full tiebreak chain (weakest-end):
        --   cv ASC -> prior-round cv ASC -> [h2h loser] -> Copeland ASC
        --   -> Coombs (last-place) DESC -> Borda ASC -> hash.
        SELECT pick.oid INTO v_loser FROM (
            SELECT o.id AS oid, COALESCE(cv.cv,0) AS cvv,
                   COALESCE((SELECT pr.cv FROM _rounds pr
                             WHERE pr.oid=o.id AND pr.round_num=v_round-1), -1) AS prior_cv,
                   s.copeland, s.lastv, s.bpts
            FROM options o
            LEFT JOIN _cv cv ON cv.oid=o.id
            JOIN _sig s ON s.oid=o.id
            WHERE o.poll_id=p_poll_id
              AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected)
        ) pick
        ORDER BY pick.cvv ASC,
                 pick.prior_cv ASC,
                 pick.copeland ASC,
                 pick.lastv DESC,
                 pick.bpts ASC,
                 md5(p_poll_id::text||pick.oid::text)
        LIMIT 1;

        -- Head-to-head override: if EXACTLY two candidates are tied for lowest
        -- through cv AND prior_cv, eliminate the direct pairwise loser.
        DECLARE
            v_tiecount int; a uuid; b uuid; ab bigint; ba bigint; v_low numeric;
        BEGIN
            SELECT COALESCE(MIN(cvv),0) INTO v_low FROM (
                SELECT COALESCE(cv.cv,0) AS cvv FROM options o
                LEFT JOIN _cv cv ON cv.oid=o.id
                WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _eliminated)
                  AND o.id NOT IN (SELECT oid FROM _elected)
            ) z;
            -- candidates tied at lowest cv AND same prior cv as the picked loser
            SELECT COUNT(*) INTO v_tiecount FROM options o
            LEFT JOIN _cv cv ON cv.oid=o.id
            WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _eliminated)
              AND o.id NOT IN (SELECT oid FROM _elected)
              AND COALESCE(cv.cv,0)=v_low
              AND COALESCE((SELECT pr.cv FROM _rounds pr WHERE pr.oid=o.id AND pr.round_num=v_round-1),-1)
                  = COALESCE((SELECT pr.cv FROM _rounds pr WHERE pr.oid=v_loser AND pr.round_num=v_round-1),-1);
            IF v_tiecount = 2 THEN
                SELECT p.a_id, p.b_id INTO a,b FROM (
                    SELECT (array_agg(o.id ORDER BY o.id::text))[1] AS a_id,
                           (array_agg(o.id ORDER BY o.id::text))[2] AS b_id
                    FROM options o LEFT JOIN _cv cv ON cv.oid=o.id
                    WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _eliminated)
                      AND o.id NOT IN (SELECT oid FROM _elected)
                      AND COALESCE(cv.cv,0)=v_low
                      AND COALESCE((SELECT pr.cv FROM _rounds pr WHERE pr.oid=o.id AND pr.round_num=v_round-1),-1)
                          = COALESCE((SELECT pr.cv FROM _rounds pr WHERE pr.oid=v_loser AND pr.round_num=v_round-1),-1)
                ) p;
                SELECT pm.a_over_b, pm.b_over_a INTO ab,ba
                FROM pairwise_matrix(p_poll_id) pm WHERE pm.option_a=a AND pm.option_b=b;
                IF ab > ba THEN v_loser := b;      -- a beats b -> eliminate b
                ELSIF ba > ab THEN v_loser := a;   -- b beats a -> eliminate a
                END IF;
            END IF;
        END;

        UPDATE _rounds SET event='eliminated'
        WHERE _rounds.round_num=v_round AND _rounds.oid=v_loser;
        INSERT INTO _eliminated VALUES (v_loser);

        -- Elimination transfer: ballots held by loser advance at FULL weight
        -- to next continuing pref.
        UPDATE _bstate bs
        SET holder_oid = (SELECT r2.option_id FROM rankings r2
                          WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                            AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                            AND r2.option_id NOT IN (SELECT oid FROM _elected)
                          ORDER BY r2.rank LIMIT 1),
            holder_rank = (SELECT r2.rank FROM rankings r2
                          WHERE r2.ballot_id=bs.ballot_id AND r2.rank > bs.holder_rank
                            AND r2.option_id NOT IN (SELECT oid FROM _eliminated)
                            AND r2.option_id NOT IN (SELECT oid FROM _elected)
                          ORDER BY r2.rank LIMIT 1)
        WHERE bs.holder_oid = v_loser AND bs.weight > 0;

        DROP TABLE _cv;
    END LOOP;

    DROP TABLE IF EXISTS _cv;

    RETURN QUERY
    SELECT rd.round_num, rd.oid, o.label, rd.cv, rd.event,
           sg.copeland, sg.lastv, sg.bpts,
           (SELECT pr.cv FROM _rounds pr
            WHERE pr.oid=rd.oid AND pr.round_num=rd.round_num-1) AS prior_cv
    FROM _rounds rd
    JOIN options o ON o.id=rd.oid
    JOIN _sig sg ON sg.oid=rd.oid
    ORDER BY rd.round_num, rd.cv DESC, o.label;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_sobo(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, strict_pos bigint, option_id uuid, label text, borda_score bigint, copeland_score bigint, differential bigint, first_votes bigint, last_votes bigint, decided_by text, tiebreak_note text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH depth AS (
        SELECT COALESCE((config->>'max_depth')::int, candidate_count) AS d
        FROM polls WHERE id = p_poll_id
    ),
    ranked_any AS (
        SELECT DISTINCT r.option_id AS oid
        FROM rankings r JOIN ballots b ON b.id = r.ballot_id
        WHERE b.poll_id = p_poll_id
    ),
    scored AS (
        SELECT o.id AS oid, o.label AS lbl,
               COALESCE(SUM((SELECT d FROM depth) + 1 - r.rank), 0)::bigint AS borda
        FROM options o
        LEFT JOIN rankings r ON r.option_id = o.id
        LEFT JOIN ballots  b ON b.id = r.ballot_id AND b.poll_id = p_poll_id
        WHERE o.poll_id = p_poll_id GROUP BY o.id, o.label
    ),
    firsts AS (
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank = 1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id = o.id
        LEFT JOIN ballots  b ON b.id = r.ballot_id AND b.poll_id = p_poll_id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    ),
    ccount_lp AS ( SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id ),
    bcount_lp AS (
        SELECT b.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots b JOIN rankings r ON r.ballot_id=b.id
        WHERE b.poll_id=p_poll_id GROUP BY b.id
    ),
    lasts AS (   -- two-case static last-place (unranked takes precedence)
        SELECT o.id AS oid,
          ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked < (SELECT n FROM ccount_lp)
              AND NOT EXISTS ( SELECT 1 FROM rankings r3
                WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id ) )
          + ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked = (SELECT n FROM ccount_lp)
              AND EXISTS ( SELECT 1 FROM rankings r2
                WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                  AND r2.rank=bc.worst ) )
          ::bigint AS lv
        FROM options o WHERE o.poll_id = p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(
            CASE
              WHEN pm.margin > 0 THEN 3
              WHEN pm.margin = 0
                   AND o.id IN (SELECT oid FROM ranked_any)
                   AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
              ELSE 0
            END
          ),0)::bigint AS cs,
          COALESCE(SUM(pm.margin),0)::bigint AS diff
        FROM options o
        LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a = o.id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    ),
    base AS (
        SELECT s.oid, s.lbl, s.borda, c.cs AS copeland, c.diff AS differential,
               f.fv AS firstv, l.lv AS lastv,
               md5(p_poll_id::text || s.oid::text) AS seed,
               COUNT(*) OVER (PARTITION BY s.borda) AS tie_group_size
        FROM scored s JOIN firsts f ON f.oid=s.oid JOIN lasts l ON l.oid=s.oid JOIN cope c ON c.oid=s.oid
    ),
    twoway AS (
        SELECT b1.oid AS oid, b2.lbl AS other_lbl, pm.a_over_b, pm.b_over_a
        FROM base b1
        JOIN base b2 ON b2.borda=b1.borda AND b2.oid<>b1.oid AND b1.tie_group_size=2
        JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=b1.oid AND pm.option_b=b2.oid
    ),
    ordered AS (
        SELECT base.*, tw.other_lbl, tw.a_over_b, tw.b_over_a,
            ROW_NUMBER() OVER (
                ORDER BY base.borda DESC,
                    CASE WHEN tw.oid IS NOT NULL THEN (tw.b_over_a - tw.a_over_b) ELSE 0 END ASC,
                    base.copeland DESC, base.differential DESC,
                    base.firstv DESC, base.lastv ASC, base.seed
            ) AS strict_pos,
            RANK() OVER (ORDER BY base.borda DESC) AS display_pos
        FROM base LEFT JOIN twoway tw ON tw.oid = base.oid
    )
    SELECT
        display_pos::bigint AS rank_position,
        strict_pos::bigint  AS strict_pos,
        oid, lbl, borda,
        copeland, differential, firstv, lastv,
        CASE WHEN tie_group_size=1 THEN 'score'
             WHEN a_over_b IS NOT NULL AND a_over_b<>b_over_a THEN 'direct_h2h'
             ELSE 'chain' END AS decided_by,
        CASE WHEN a_over_b IS NOT NULL AND a_over_b>b_over_a
             THEN 'beat '||other_lbl||' directly '||a_over_b||'-'||b_over_a ELSE NULL END AS tiebreak_note
    FROM ordered ORDER BY strict_pos;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_soco(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    SELECT r.rank_position, r.option_id, r.label
    FROM rp_ranking(p_poll_id) r
    ORDER BY r.rank_position;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_swba(p_poll_id uuid)
 RETURNS TABLE(round_num integer, option_id uuid, label text, borda_score bigint, event text, decided_by text, tied_count integer, copeland_score bigint, first_votes bigint, last_votes bigint, prev_borda_score bigint)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$ SELECT * FROM tally_baldwin_core(p_poll_id, 1); $function$
;
CREATE OR REPLACE FUNCTION public.tally_swbo(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text, borda_score bigint, copeland_score bigint, differential bigint, first_votes bigint, last_votes bigint, decided_by text, tiebreak_note text, is_winner boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH depth AS (
        SELECT COALESCE((config->>'max_depth')::int, candidate_count) AS d
        FROM polls WHERE id = p_poll_id
    ),
    ranked_any AS (
        SELECT DISTINCT r.option_id AS oid
        FROM rankings r JOIN ballots b ON b.id = r.ballot_id
        WHERE b.poll_id = p_poll_id
    ),
    scored AS (
        SELECT o.id AS oid, o.label AS lbl,
               COALESCE(SUM((SELECT d FROM depth) + 1 - r.rank), 0)::bigint AS borda
        FROM options o
        LEFT JOIN rankings r ON r.option_id = o.id
        LEFT JOIN ballots  b ON b.id = r.ballot_id AND b.poll_id = p_poll_id
        WHERE o.poll_id = p_poll_id GROUP BY o.id, o.label
    ),
    firsts AS (
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank = 1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id = o.id
        LEFT JOIN ballots  b ON b.id = r.ballot_id AND b.poll_id = p_poll_id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    ),
    ccount_lp AS ( SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id ),
    bcount_lp AS (
        SELECT b.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots b JOIN rankings r ON r.ballot_id=b.id
        WHERE b.poll_id=p_poll_id GROUP BY b.id
    ),
    lasts AS (   -- two-case static last-place (unranked takes precedence)
        SELECT o.id AS oid,
          ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked < (SELECT n FROM ccount_lp)
              AND NOT EXISTS ( SELECT 1 FROM rankings r3
                WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id ) )
          + ( SELECT COUNT(*) FROM bcount_lp bc
            WHERE bc.nranked = (SELECT n FROM ccount_lp)
              AND EXISTS ( SELECT 1 FROM rankings r2
                WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                  AND r2.rank=bc.worst ) )
          ::bigint AS lv
        FROM options o WHERE o.poll_id = p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(
            CASE
              WHEN pm.margin > 0 THEN 3
              WHEN pm.margin = 0
                   AND o.id IN (SELECT oid FROM ranked_any)
                   AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
              ELSE 0
            END
          ),0)::bigint AS cs,
          COALESCE(SUM(pm.margin),0)::bigint AS diff
        FROM options o
        LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a = o.id
        WHERE o.poll_id = p_poll_id GROUP BY o.id
    ),
    base AS (
        SELECT s.oid, s.lbl, s.borda, c.cs AS copeland, c.diff AS differential,
               f.fv AS firstv, l.lv AS lastv,
               md5(p_poll_id::text || s.oid::text) AS seed,
               COUNT(*) OVER (PARTITION BY s.borda) AS tie_group_size
        FROM scored s JOIN firsts f ON f.oid=s.oid JOIN lasts l ON l.oid=s.oid JOIN cope c ON c.oid=s.oid
    ),
    twoway AS (
        SELECT b1.oid AS oid, b2.lbl AS other_lbl, pm.a_over_b, pm.b_over_a
        FROM base b1
        JOIN base b2 ON b2.borda=b1.borda AND b2.oid<>b1.oid AND b1.tie_group_size=2
        JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=b1.oid AND pm.option_b=b2.oid
    ),
    ordered AS (
        SELECT base.*, tw.other_lbl, tw.a_over_b, tw.b_over_a,
            ROW_NUMBER() OVER (
                ORDER BY base.borda DESC,
                    CASE WHEN tw.oid IS NOT NULL THEN (tw.b_over_a - tw.a_over_b) ELSE 0 END ASC,
                    base.copeland DESC, base.differential DESC,
                    base.firstv DESC, base.lastv ASC, base.seed
            ) AS strict_pos,
            RANK() OVER (ORDER BY base.borda DESC) AS display_pos
        FROM base LEFT JOIN twoway tw ON tw.oid = base.oid
    )
    SELECT
        display_pos::bigint AS rank_position, oid, lbl, borda,
        copeland, differential, firstv, lastv,
        CASE WHEN tie_group_size=1 THEN 'score'
             WHEN a_over_b IS NOT NULL AND a_over_b<>b_over_a THEN 'direct_h2h'
             ELSE 'chain' END AS decided_by,
        CASE WHEN a_over_b IS NOT NULL AND a_over_b>b_over_a
             THEN 'beat '||other_lbl||' directly '||a_over_b||'-'||b_over_a ELSE NULL END AS tiebreak_note,
        (strict_pos = 1) AS is_winner
    FROM ordered ORDER BY strict_pos;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_swbu(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text, bucklin_total bigint, prev_bucklin_total bigint, crossed_round integer, copeland_score bigint, first_votes bigint, borda_score bigint, last_votes bigint, is_winner boolean, decided_by text, tiebreak_note text)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$ SELECT * FROM tally_bucklin_core(p_poll_id, false); $function$
;
CREATE OR REPLACE FUNCTION public.tally_swco(p_poll_id uuid)
 RETURNS TABLE(rank_position bigint, option_id uuid, label text, is_winner boolean)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    SELECT
        r.rank_position,
        r.option_id,
        r.label,
        (r.rank_position = 1) AS is_winner
    FROM rp_ranking(p_poll_id) r
    ORDER BY r.rank_position;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_swib(p_poll_id uuid)
 RETURNS TABLE(round_num integer, option_id uuid, label text, borda_score bigint, votes bigint, continuing bigint, event text, copeland_score bigint, first_votes bigint, last_votes bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_round        int := 0;
    v_continuing   bigint;
    v_threshold    numeric;
    v_leader       uuid;
    v_leader_votes bigint;
    v_active_count int;
    v_fewest_borda bigint;
    v_loser        uuid;
    v_depth        int;
BEGIN
    SELECT COALESCE((config->>'max_depth')::int, candidate_count)
      INTO v_depth FROM polls WHERE id = p_poll_id;

    -- Static per-option signals: Borda (elimination metric) + tiebreak signals.
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH ranked_any AS (
        SELECT DISTINCT r.option_id AS oid
        FROM rankings r JOIN ballots b ON b.id = r.ballot_id
        WHERE b.poll_id = p_poll_id
    ),
    borda AS (
        SELECT o.id AS oid,
          COALESCE(SUM(v_depth + 1 - r.rank),0)::bigint AS bpts
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(CASE WHEN pm.margin>0 THEN 3
                            WHEN pm.margin=0
                                 AND o.id IN (SELECT oid FROM ranked_any)
                                 AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                            ELSE 0 END),0)::bigint AS copeland
        FROM options o
        LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=o.id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    firsts AS (   -- initial first-place (static)
        SELECT o.id AS oid, COUNT(*) FILTER (WHERE r.rank=1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    ccount AS ( SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id ),
    bcount AS (
        SELECT b.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots b JOIN rankings r ON r.ballot_id=b.id
        WHERE b.poll_id=p_poll_id GROUP BY b.id
    ),
    coombs AS (   -- two-case static last-place (unranked takes precedence)
        SELECT o.id AS oid,
          ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked < (SELECT n FROM ccount)
              AND NOT EXISTS (SELECT 1 FROM rankings r3
                              WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id) )
          + ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked = (SELECT n FROM ccount)
              AND EXISTS (SELECT 1 FROM rankings r2
                          WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                            AND r2.rank=bc.worst) )
          ::bigint AS lastvotes
        FROM options o WHERE o.poll_id=p_poll_id
    )
    SELECT o.id AS oid, o.label AS lbl,
           bo.bpts, c.copeland, f.fv AS firstv, cm.lastvotes,
           md5(p_poll_id::text||o.id::text) AS seed
    FROM options o
    JOIN borda bo ON bo.oid=o.id
    JOIN cope c ON c.oid=o.id
    JOIN firsts f ON f.oid=o.id
    JOIN coombs cm ON cm.oid=o.id
    WHERE o.poll_id=p_poll_id;

    CREATE TEMP TABLE _elim (oid uuid) ON COMMIT DROP;

    CREATE TEMP TABLE _rounds (
        round_num  int, oid uuid, borda_score bigint,
        votes bigint, continuing bigint, event text
    ) ON COMMIT DROP;

    LOOP
        v_round := v_round + 1;

        -- Current first-choice counts among continuing ballots.
        CREATE TEMP TABLE _counts ON COMMIT DROP AS
        WITH tops AS (
            SELECT b.id AS ballot_id,
                   (SELECT r.option_id FROM rankings r
                    WHERE r.ballot_id=b.id
                      AND r.option_id NOT IN (SELECT oid FROM _elim)
                    ORDER BY r.rank LIMIT 1) AS top_oid
            FROM ballots b WHERE b.poll_id=p_poll_id
        )
        SELECT top_oid AS oid, COUNT(*)::bigint AS votes
        FROM tops WHERE top_oid IS NOT NULL GROUP BY top_oid;

        SELECT COALESCE(SUM(_counts.votes),0) INTO v_continuing FROM _counts;

        -- Record round: every active candidate, with static Borda + current votes.
        INSERT INTO _rounds (round_num, oid, borda_score, votes, continuing, event)
        SELECT v_round, o.id, s.bpts, COALESCE(cnt.votes,0), v_continuing, NULL
        FROM options o
        JOIN _sig s ON s.oid=o.id
        LEFT JOIN _counts cnt ON cnt.oid=o.id
        WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim);

        SELECT COUNT(*) INTO v_active_count
        FROM options o
        WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim);

        -- Majority check
        v_threshold := v_continuing::numeric / 2;
        SELECT _counts.oid, _counts.votes INTO v_leader, v_leader_votes
        FROM _counts ORDER BY _counts.votes DESC LIMIT 1;

        IF v_leader_votes > v_threshold THEN
            UPDATE _rounds SET event='winner'
            WHERE _rounds.round_num=v_round AND _rounds.oid=v_leader;
            DROP TABLE _counts;
            EXIT;
        END IF;

        IF v_active_count <= 1 THEN
            UPDATE _rounds SET event='winner'
            WHERE _rounds.round_num=v_round AND _rounds.oid=v_leader;
            DROP TABLE _counts;
            EXIT;
        END IF;

        -- Elimination: fewest STATIC Borda among survivors.
        SELECT MIN(s.bpts) INTO v_fewest_borda
        FROM options o JOIN _sig s ON s.oid=o.id
        WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim);

        -- Tiebreak among those tied for fewest Borda -> pick loser.
        SELECT tie.oid INTO v_loser
        FROM (
            SELECT s.oid, s.copeland, s.firstv, s.lastvotes, s.seed
            FROM options o JOIN _sig s ON s.oid=o.id
            WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim)
              AND s.bpts = v_fewest_borda
        ) tie
        ORDER BY
            tie.copeland ASC,     -- step 2: lowest Copeland eliminated
            tie.firstv ASC,       -- step 3: fewest first-place eliminated
            tie.lastvotes DESC,   -- step 4: most last-place eliminated
            tie.seed              -- step 5: hash
        LIMIT 1;

        -- Step 1 head-to-head override: exactly two tied for fewest Borda,
        -- eliminate the direct h2h loser.
        IF (SELECT COUNT(*) FROM options o JOIN _sig s ON s.oid=o.id
            WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim)
              AND s.bpts=v_fewest_borda) = 2 THEN
            DECLARE
                a uuid; b uuid; ab bigint; ba bigint;
            BEGIN
                SELECT a_id, b_id INTO a,b FROM (
                    SELECT (array_agg(s.oid ORDER BY s.oid::text))[1] AS a_id,
                           (array_agg(s.oid ORDER BY s.oid::text))[2] AS b_id
                    FROM options o JOIN _sig s ON s.oid=o.id
                    WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim)
                      AND s.bpts=v_fewest_borda
                ) pair;
                SELECT pm.a_over_b, pm.b_over_a INTO ab, ba
                FROM pairwise_matrix(p_poll_id) pm
                WHERE pm.option_a=a AND pm.option_b=b;
                IF ab > ba THEN v_loser := b;
                ELSIF ba > ab THEN v_loser := a;
                END IF;
            END;
        END IF;

        UPDATE _rounds SET event='eliminated'
        WHERE _rounds.round_num=v_round AND _rounds.oid=v_loser;
        INSERT INTO _elim VALUES (v_loser);

        DROP TABLE _counts;
    END LOOP;

    DROP TABLE IF EXISTS _counts;

    RETURN QUERY
    SELECT rd.round_num, rd.oid, o.label, rd.borda_score, rd.votes, rd.continuing, rd.event,
           sg.copeland, sg.firstv, sg.lastvotes
    FROM _rounds rd JOIN options o ON o.id=rd.oid
    JOIN _sig sg ON sg.oid=rd.oid
    ORDER BY rd.round_num, rd.borda_score ASC, o.label;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_swic(p_poll_id uuid)
 RETURNS TABLE(round_num integer, option_id uuid, label text, lastplace bigint, continuing bigint, event text, copeland_score bigint, first_votes bigint, borda_score bigint, prior_lastplace bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_round        int := 0;
    v_continuing   bigint;
    v_threshold    numeric;
    v_leader       uuid;
    v_leader_votes bigint;
    v_active_count int;
    v_most         bigint;
    v_loser        uuid;
    v_depth        int;
BEGIN
    SELECT COALESCE((config->>'max_depth')::int, candidate_count)
      INTO v_depth FROM polls WHERE id = p_poll_id;

    -- Static per-option tiebreak signals (Copeland 3/1/0, initial first-place, Borda).
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH ranked_any AS (
        SELECT DISTINCT r.option_id AS oid
        FROM rankings r JOIN ballots b ON b.id = r.ballot_id
        WHERE b.poll_id = p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(CASE WHEN pm.margin>0 THEN 3
                            WHEN pm.margin=0
                                 AND o.id IN (SELECT oid FROM ranked_any)
                                 AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                            ELSE 0 END),0)::bigint AS copeland
        FROM options o
        LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=o.id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    firsts AS (   -- INITIAL first-place votes (static, from round-1 ballots)
        SELECT o.id AS oid,
               COUNT(*) FILTER (WHERE r.rank=1)::bigint AS fv
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    borda AS (
        SELECT o.id AS oid,
          COALESCE(SUM(v_depth + 1 - r.rank),0)::bigint AS bpts
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    )
    SELECT o.id AS oid, o.label AS lbl,
           c.copeland, f.fv AS firstv, bo.bpts,
           md5(p_poll_id::text||o.id::text) AS seed
    FROM options o
    JOIN cope c ON c.oid=o.id
    JOIN firsts f ON f.oid=o.id
    JOIN borda bo ON bo.oid=o.id
    WHERE o.poll_id=p_poll_id;

    CREATE TEMP TABLE _elim (oid uuid) ON COMMIT DROP;

    CREATE TEMP TABLE _rounds (
        round_num  int,
        oid        uuid,
        lastplace  bigint,
        continuing bigint,
        event      text
    ) ON COMMIT DROP;

    LOOP
        v_round := v_round + 1;

        -- Continuing ballots = ballots with at least one surviving ranked candidate.
        SELECT COUNT(*) INTO v_continuing
        FROM ballots b
        WHERE b.poll_id = p_poll_id
          AND EXISTS (
              SELECT 1 FROM rankings r
              WHERE r.ballot_id=b.id
                AND r.option_id NOT IN (SELECT oid FROM _elim)
          );

        -- Compute this round's LAST-PLACE points via the two-case rule.
        CREATE TEMP TABLE _lp ON COMMIT DROP AS
        WITH surviving AS (
            SELECT o.id AS oid FROM options o
            WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim)
        ),
        -- ballots that still have at least one surviving ranked candidate
        active_ballots AS (
            SELECT b.id AS ballot_id
            FROM ballots b
            WHERE b.poll_id=p_poll_id
              AND EXISTS (SELECT 1 FROM rankings r
                          WHERE r.ballot_id=b.id
                            AND r.option_id IN (SELECT oid FROM surviving))
        ),
        -- for each active ballot: does it have any UNRANKED surviving candidate?
        ballot_unranked AS (
            SELECT ab.ballot_id,
                   s.oid AS survivor
            FROM active_ballots ab
            CROSS JOIN surviving s
            WHERE NOT EXISTS (
                SELECT 1 FROM rankings r
                WHERE r.ballot_id=ab.ballot_id AND r.option_id=s.oid
            )
        ),
        -- Case 1 points: each unranked survivor on a ballot gets a point,
        -- but ONLY for ballots that have at least one unranked survivor.
        case1 AS (
            SELECT survivor AS oid, COUNT(*)::bigint AS pts
            FROM ballot_unranked
            GROUP BY survivor
        ),
        -- ballots WITH at least one unranked survivor (Case 1 ballots)
        case1_ballots AS (
            SELECT DISTINCT ballot_id FROM ballot_unranked
        ),
        -- Case 2 ballots: active ballots with NO unranked survivor.
        -- The lowest-ranked surviving candidate gets the point.
        case2 AS (
            SELECT low.oid, COUNT(*)::bigint AS pts
            FROM (
                SELECT ab.ballot_id,
                       (SELECT r.option_id
                        FROM rankings r
                        WHERE r.ballot_id=ab.ballot_id
                          AND r.option_id IN (SELECT oid FROM surviving)
                        ORDER BY r.rank DESC
                        LIMIT 1) AS oid
                FROM active_ballots ab
                WHERE ab.ballot_id NOT IN (SELECT ballot_id FROM case1_ballots)
            ) low
            WHERE low.oid IS NOT NULL
            GROUP BY low.oid
        )
        SELECT s.oid,
               COALESCE(c1.pts,0) + COALESCE(c2.pts,0) AS lastplace
        FROM surviving s
        LEFT JOIN case1 c1 ON c1.oid=s.oid
        LEFT JOIN case2 c2 ON c2.oid=s.oid;

        -- Record this round's last-place counts for active options.
        INSERT INTO _rounds (round_num, oid, lastplace, continuing, event)
        SELECT v_round, lp.oid, lp.lastplace, v_continuing, NULL
        FROM _lp lp;

        SELECT COUNT(*) INTO v_active_count
        FROM options o
        WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim);

        -- Winning check: majority of continuing ballots by FIRST-choice
        -- (Coombs still elects on majority support, not fewest last-place).
        -- Compute current top-choice counts to find a majority winner.
        CREATE TEMP TABLE _top ON COMMIT DROP AS
        WITH tops AS (
            SELECT b.id AS ballot_id,
                   (SELECT r.option_id FROM rankings r
                    WHERE r.ballot_id=b.id
                      AND r.option_id NOT IN (SELECT oid FROM _elim)
                    ORDER BY r.rank LIMIT 1) AS top_oid
            FROM ballots b WHERE b.poll_id=p_poll_id
        )
        SELECT top_oid AS oid, COUNT(*)::bigint AS votes
        FROM tops WHERE top_oid IS NOT NULL GROUP BY top_oid;

        v_threshold := v_continuing::numeric / 2;
        SELECT _top.oid, _top.votes INTO v_leader, v_leader_votes
        FROM _top ORDER BY _top.votes DESC LIMIT 1;

        IF v_leader_votes > v_threshold THEN
            UPDATE _rounds SET event='winner'
            WHERE _rounds.round_num=v_round AND _rounds.oid=v_leader;
            DROP TABLE _lp; DROP TABLE _top;
            EXIT;
        END IF;

        DROP TABLE _top;

        -- Only one active candidate left -> winner by default.
        IF v_active_count <= 1 THEN
            UPDATE _rounds SET event='winner'
            WHERE _rounds.round_num=v_round
              AND _rounds.oid=(SELECT oid FROM options
                               WHERE poll_id=p_poll_id AND id NOT IN (SELECT oid FROM _elim) LIMIT 1);
            DROP TABLE _lp;
            EXIT;
        END IF;

        -- Elimination: MOST last-place points.
        SELECT MAX(lp.lastplace) INTO v_most FROM _lp lp;

        -- Tiebreak among those tied for most last-place -> pick loser.
        SELECT tie.oid INTO v_loser
        FROM (
            SELECT lp.oid,
                   s.copeland, s.firstv, s.bpts, s.seed
            FROM _lp lp
            JOIN _sig s ON s.oid=lp.oid
            WHERE lp.lastplace = v_most
        ) tie
        ORDER BY
            -- Step 1 backward: HIGHER last-place in most recent prior round
            -- eliminated first. NULLS LAST so no-prior-round defers.
            (SELECT pr.lastplace FROM _rounds pr
             WHERE pr.oid=tie.oid AND pr.round_num=v_round-1) DESC NULLS LAST,
            -- Step 3 Copeland ascending (lowest eliminated)
            tie.copeland ASC,
            -- Step 4 first-place ascending (fewest eliminated)
            tie.firstv ASC,
            -- Step 5 Baldwin: fewest Borda eliminated
            tie.bpts ASC,
            -- Step 6 seeded hash
            tie.seed
        LIMIT 1;

        -- Step 2 head-to-head override: exactly two tied AND their most-recent
        -- prior-round last-place equal -> eliminate the direct h2h loser.
        IF (SELECT COUNT(*) FROM _lp lp WHERE lp.lastplace=v_most) = 2 THEN
            DECLARE
                a uuid; b uuid; ab bigint; ba bigint;
            BEGIN
                SELECT a_id, b_id INTO a,b FROM (
                    SELECT (array_agg(lp.oid ORDER BY lp.oid::text))[1] AS a_id,
                           (array_agg(lp.oid ORDER BY lp.oid::text))[2] AS b_id
                    FROM _lp lp WHERE lp.lastplace=v_most
                ) pair;
                IF (SELECT pr.lastplace FROM _rounds pr WHERE pr.oid=a AND pr.round_num=v_round-1)
                   IS NOT DISTINCT FROM
                   (SELECT pr.lastplace FROM _rounds pr WHERE pr.oid=b AND pr.round_num=v_round-1)
                THEN
                    SELECT pm.a_over_b, pm.b_over_a INTO ab, ba
                    FROM pairwise_matrix(p_poll_id) pm
                    WHERE pm.option_a=a AND pm.option_b=b;
                    IF ab > ba THEN v_loser := b;
                    ELSIF ba > ab THEN v_loser := a;
                    END IF;
                END IF;
            END;
        END IF;

        UPDATE _rounds SET event='eliminated'
        WHERE _rounds.round_num=v_round AND _rounds.oid=v_loser;
        INSERT INTO _elim VALUES (v_loser);

        DROP TABLE _lp;
    END LOOP;

    DROP TABLE IF EXISTS _lp;

    RETURN QUERY
    SELECT rd.round_num, rd.oid, o.label, rd.lastplace, rd.continuing, rd.event,
           sg.copeland, sg.firstv, sg.bpts,
           (SELECT pr.lastplace FROM _rounds pr
            WHERE pr.oid=rd.oid AND pr.round_num=rd.round_num-1) AS prior_lastplace
    FROM _rounds rd JOIN options o ON o.id=rd.oid
    JOIN _sig sg ON sg.oid=rd.oid
    ORDER BY rd.round_num, rd.lastplace DESC, o.label;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tally_swit(p_poll_id uuid)
 RETURNS TABLE(round_num integer, option_id uuid, label text, votes bigint, continuing bigint, event text, copeland_score bigint, first_votes bigint, last_votes bigint, borda_score bigint, prior_votes bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_round        int := 0;
    v_continuing   bigint;
    v_threshold    numeric;
    v_leader       uuid;
    v_leader_votes bigint;
    v_active_count int;
    v_fewest       bigint;
    v_loser        uuid;
    v_batch_count  int;
    v_depth        int;
BEGIN
    SELECT COALESCE((config->>'max_depth')::int, candidate_count)
      INTO v_depth FROM polls WHERE id = p_poll_id;

    -- Static per-option signals for the deeper tiebreak steps.
    CREATE TEMP TABLE _sig ON COMMIT DROP AS
    WITH ranked_any AS (
        SELECT DISTINCT r.option_id AS oid
        FROM rankings r JOIN ballots b ON b.id = r.ballot_id
        WHERE b.poll_id = p_poll_id
    ),
    cope AS (
        SELECT o.id AS oid,
          COALESCE(SUM(CASE WHEN pm.margin>0 THEN 3
                            WHEN pm.margin=0
                                 AND o.id IN (SELECT oid FROM ranked_any)
                                 AND pm.option_b IN (SELECT oid FROM ranked_any) THEN 1
                            ELSE 0 END),0)::bigint AS copeland
        FROM options o
        LEFT JOIN pairwise_matrix(p_poll_id) pm ON pm.option_a=o.id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    ),
    ccount AS ( SELECT COUNT(*) AS n FROM options WHERE poll_id=p_poll_id ),
    bcount AS (
        SELECT b.id AS ballot_id, COUNT(r.option_id) AS nranked, MAX(r.rank) AS worst
        FROM ballots b JOIN rankings r ON r.ballot_id=b.id
        WHERE b.poll_id=p_poll_id GROUP BY b.id
    ),
    coombs AS (
        -- Two-case static last-place, unranked takes precedence:
        --   Case 1 (ballot has unranked slots): each unranked candidate gets it.
        --   Case 2 (fully ranked): only the single lowest-ranked gets it.
        SELECT o.id AS oid,
          ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked < (SELECT n FROM ccount)
              AND NOT EXISTS (SELECT 1 FROM rankings r3
                              WHERE r3.ballot_id=bc.ballot_id AND r3.option_id=o.id) )
          + ( SELECT COUNT(*) FROM bcount bc
            WHERE bc.nranked = (SELECT n FROM ccount)
              AND EXISTS (SELECT 1 FROM rankings r2
                          WHERE r2.ballot_id=bc.ballot_id AND r2.option_id=o.id
                            AND r2.rank=bc.worst) )
          ::bigint AS lastvotes
        FROM options o WHERE o.poll_id=p_poll_id
    ),
    borda AS (
        SELECT o.id AS oid,
          COALESCE(SUM(v_depth + 1 - r.rank),0)::bigint AS bpts
        FROM options o
        LEFT JOIN rankings r ON r.option_id=o.id
        LEFT JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
        WHERE o.poll_id=p_poll_id GROUP BY o.id
    )
    SELECT o.id AS oid, o.label AS lbl,
           c.copeland, cm.lastvotes, bo.bpts,
           md5(p_poll_id::text||o.id::text) AS seed
    FROM options o
    JOIN cope c ON c.oid=o.id
    JOIN coombs cm ON cm.oid=o.id
    JOIN borda bo ON bo.oid=o.id
    WHERE o.poll_id=p_poll_id;

    -- Eliminated set (accumulates).
    CREATE TEMP TABLE _elim (oid uuid) ON COMMIT DROP;

    -- Per-round recorded counts (for backward tiebreak + final output).
    CREATE TEMP TABLE _rounds (
        round_num  int,
        oid        uuid,
        votes      bigint,
        continuing bigint,
        event      text
    ) ON COMMIT DROP;

    LOOP
        v_round := v_round + 1;

        -- Count current top choice per continuing ballot.
        CREATE TEMP TABLE _counts ON COMMIT DROP AS
        WITH tops AS (
            SELECT b.id AS ballot_id,
                   (SELECT r.option_id
                    FROM rankings r
                    WHERE r.ballot_id = b.id
                      AND r.option_id NOT IN (SELECT oid FROM _elim)
                    ORDER BY r.rank
                    LIMIT 1) AS top_oid
            FROM ballots b
            WHERE b.poll_id = p_poll_id
        )
        SELECT top_oid AS oid, COUNT(*)::bigint AS votes
        FROM tops WHERE top_oid IS NOT NULL
        GROUP BY top_oid;

        SELECT COALESCE(SUM(_counts.votes),0) INTO v_continuing FROM _counts;

        -- Record this round's counts for every still-active option
        -- (active = not eliminated). Options with no current votes get 0.
        INSERT INTO _rounds (round_num, oid, votes, continuing, event)
        SELECT v_round, o.id,
               COALESCE(cnt.votes,0),
               v_continuing,
               NULL
        FROM options o
        LEFT JOIN _counts cnt ON cnt.oid = o.id
        WHERE o.poll_id = p_poll_id
          AND o.id NOT IN (SELECT oid FROM _elim);

        -- Active count
        SELECT COUNT(*) INTO v_active_count
        FROM options o
        WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim);

        -- Step 2: majority check
        v_threshold := v_continuing::numeric / 2;
        SELECT _counts.oid, _counts.votes INTO v_leader, v_leader_votes
        FROM _counts ORDER BY _counts.votes DESC LIMIT 1;

        IF v_leader_votes > v_threshold THEN
            UPDATE _rounds SET event='winner'
            WHERE _rounds.round_num=v_round AND _rounds.oid=v_leader;
            EXIT;
        END IF;

        -- Step 3: round 1 batch-eliminate zero-vote candidates
        IF v_round = 1 THEN
            SELECT COUNT(*) INTO v_batch_count
            FROM options o
            WHERE o.poll_id=p_poll_id
              AND o.id NOT IN (SELECT oid FROM _elim)
              AND o.id NOT IN (SELECT oid FROM _counts);
            IF v_batch_count > 0 THEN
                UPDATE _rounds SET event='batch_eliminated'
                WHERE _rounds.round_num=v_round
                  AND _rounds.oid IN (
                    SELECT o.id FROM options o
                    WHERE o.poll_id=p_poll_id
                      AND o.id NOT IN (SELECT oid FROM _elim)
                      AND o.id NOT IN (SELECT oid FROM _counts)
                  );
                INSERT INTO _elim
                SELECT o.id FROM options o
                WHERE o.poll_id=p_poll_id
                  AND o.id NOT IN (SELECT oid FROM _elim)
                  AND o.id NOT IN (SELECT oid FROM _counts);
                DROP TABLE _counts;
                CONTINUE;  -- restart loop (step 6 -> back to step 1)
            END IF;
        END IF;

        -- Only one active candidate left -> they win by default.
        IF v_active_count <= 1 THEN
            UPDATE _rounds SET event='winner'
            WHERE _rounds.round_num=v_round AND _rounds.oid=v_leader;
            EXIT;
        END IF;

        -- Step 4: find fewest-votes candidate(s) among active
        SELECT MIN(COALESCE(cnt.votes,0)) INTO v_fewest
        FROM options o
        LEFT JOIN _counts cnt ON cnt.oid=o.id
        WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim);

        -- Candidates tied for fewest -> apply tiebreak chain to pick loser.
        -- Build candidate list with all tiebreak signals, ordered so the
        -- FIRST row is the one to eliminate.
        SELECT tie.oid INTO v_loser
        FROM (
            SELECT o.id AS oid,
                   COALESCE(cnt.votes,0) AS votes,
                   s.copeland, s.lastvotes, s.bpts, s.seed
            FROM options o
            LEFT JOIN _counts cnt ON cnt.oid=o.id
            JOIN _sig s ON s.oid=o.id
            WHERE o.poll_id=p_poll_id
              AND o.id NOT IN (SELECT oid FROM _elim)
              AND COALESCE(cnt.votes,0) = v_fewest
        ) tie
        ORDER BY
            -- Step 1 backward tiebreak (Option X): fewest votes in the
            -- MOST RECENT prior round only (round v_round-1). If tied there,
            -- or if no prior round exists, this is a no-op and the next
            -- criteria decide. NULLS LAST so a missing prior round doesn't
            -- wrongly sort a candidate first.
            (SELECT pr.votes
             FROM _rounds pr
             WHERE pr.oid=tie.oid AND pr.round_num = v_round - 1) ASC NULLS LAST,
            -- Step 3 Copeland ascending (lowest eliminated)
            tie.copeland ASC,
            -- Step 4 Coombs: most last-place eliminated
            tie.lastvotes DESC,
            -- Step 5 Baldwin: fewest Borda eliminated
            tie.bpts ASC,
            -- Step 6 seeded hash
            tie.seed
        LIMIT 1;
        -- NOTE: step 2 (direct head-to-head for two-way ties) is applied
        -- below as an override when exactly two are tied.

        -- Step 2 override: if exactly two candidates tie for fewest AND
        -- their direct head-to-head is decisive, eliminate the loser.
        IF (SELECT COUNT(*) FROM options o
            LEFT JOIN _counts cnt ON cnt.oid=o.id
            WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim)
              AND COALESCE(cnt.votes,0)=v_fewest) = 2 THEN
            DECLARE
                a uuid; b uuid; ab bigint; ba bigint;
            BEGIN
                SELECT a_id, b_id INTO a, b FROM (
                    SELECT
                        (array_agg(o.id ORDER BY o.id::text))[1] AS a_id,
                        (array_agg(o.id ORDER BY o.id::text))[2] AS b_id
                    FROM options o LEFT JOIN _counts cnt ON cnt.oid=o.id
                    WHERE o.poll_id=p_poll_id AND o.id NOT IN (SELECT oid FROM _elim)
                      AND COALESCE(cnt.votes,0)=v_fewest
                ) pair;
                SELECT pm.a_over_b, pm.b_over_a INTO ab, ba
                FROM pairwise_matrix(p_poll_id) pm
                WHERE pm.option_a=a AND pm.option_b=b;
                -- Only override with head-to-head if the backward step didn't
                -- already separate them, i.e. their MOST RECENT prior-round
                -- votes are equal (or both absent). Uses IS NOT DISTINCT FROM
                -- so two NULLs (no prior round) count as equal.
                IF (SELECT pr.votes FROM _rounds pr WHERE pr.oid=a AND pr.round_num=v_round-1)
                   IS NOT DISTINCT FROM
                   (SELECT pr.votes FROM _rounds pr WHERE pr.oid=b AND pr.round_num=v_round-1)
                THEN
                    IF ab > ba THEN v_loser := b;    -- a beats b -> eliminate b
                    ELSIF ba > ab THEN v_loser := a; -- b beats a -> eliminate a
                    END IF;
                END IF;
            END;
        END IF;

        -- Eliminate the chosen loser.
        UPDATE _rounds SET event='eliminated'
        WHERE _rounds.round_num=v_round AND _rounds.oid=v_loser;
        INSERT INTO _elim VALUES (v_loser);

        DROP TABLE _counts;
    END LOOP;

    DROP TABLE IF EXISTS _counts;

    RETURN QUERY
    SELECT rd.round_num, rd.oid, o.label, rd.votes, rd.continuing, rd.event,
           sg.copeland,
           (SELECT COUNT(*) FILTER (WHERE r.rank=1)::bigint FROM rankings r
            JOIN ballots b ON b.id=r.ballot_id AND b.poll_id=p_poll_id
            WHERE r.option_id=rd.oid) AS first_votes,
           sg.lastvotes,
           sg.bpts,
           (SELECT pr.votes FROM _rounds pr
            WHERE pr.oid=rd.oid AND pr.round_num=rd.round_num-1) AS prior_votes
    FROM _rounds rd
    JOIN options o ON o.id = rd.oid
    JOIN _sig sg ON sg.oid = rd.oid
    ORDER BY rd.round_num, rd.votes DESC, o.label;
END;
$function$
;
CREATE OR REPLACE FUNCTION public.tournament_param_options(p_poll_id uuid)
 RETURNS TABLE(group_count integer, per_group integer, advancers_per_group integer, total_advancers integer, seat_count_max integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
    WITH p AS (
        SELECT candidate_count AS n FROM polls WHERE id = p_poll_id
    ),
    groups AS (                     -- every G that divides N evenly, G>=2, C>=2
        SELECT g AS group_count, (SELECT n FROM p) / g AS per_group
        FROM generate_series(2, (SELECT n FROM p) / 2) g
        WHERE (SELECT n FROM p) % g = 0
          AND (SELECT n FROM p) / g >= 2
    )
    SELECT gr.group_count,
           gr.per_group,
           k AS advancers_per_group,
           gr.group_count * k      AS total_advancers,
           gr.group_count * k - 1  AS seat_count_max
    FROM groups gr
    CROSS JOIN LATERAL generate_series(1, gr.per_group - 1) k  -- 1 <= k <= C-1
    ORDER BY gr.group_count, k;
$function$
;

-- Who may run the two visitor functions, and the test helper that shows ballots.
REVOKE ALL ON FUNCTION public.get_poll(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.submit_ballot(text, text, uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_poll(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_ballot(text, text, uuid[]) TO anon, authenticated;
REVOKE ALL ON FUNCTION public.stv_stage2_test(uuid, uuid) FROM PUBLIC, anon, authenticated;

-- ---------- Creating and managing polls by admin link ----------

-- Create a ranked poll. Returns the public share code and the private admin code.
CREATE FUNCTION public.create_poll(
    p_title text, p_description text, p_options text[],
    p_typekey text, p_seat_count integer, p_max_depth integer,
    p_min_depth integer DEFAULT NULL, p_theme text DEFAULT 'standard')
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_title   text := btrim(coalesce(p_title, ''));
    v_desc    text := nullif(btrim(coalesce(p_description, '')), '');
    v_labels  text[];
    v_count   integer;
    v_outcome text := left(p_typekey, 2);
    v_seats   integer;
    v_format  text := right(p_typekey, 2);
    v_min_low integer;
    v_min     integer;
    v_max_low integer;
    v_depth   integer;
    v_poll    uuid;
    v_share   text;
    v_admin   text;
BEGIN
    IF v_title = '' OR length(v_title) > 120 THEN
        RAISE EXCEPTION 'Add a title of 120 characters or fewer.';
    END IF;
    IF length(v_desc) > 1000 THEN
        RAISE EXCEPTION 'Keep the description to 1,000 characters or fewer.';
    END IF;
    IF p_typekey IS NULL OR p_typekey NOT IN (
        'SWBO','SWCO','SWBU','SWBA','SWIT','SWIB','SWIC',
        'MWBO','MWCO','MWBU','MWBA','MWST','MWSB','MWSC','SOBO','SOCO') THEN
        RAISE EXCEPTION 'Choose a counting method.';
    END IF;
    IF coalesce(cardinality(p_options), 0) > 200 THEN
        RAISE EXCEPTION 'A poll can have at most 50 options.';
    END IF;

    SELECT array_agg(btrim(x) ORDER BY pos) INTO v_labels
    FROM unnest(p_options) WITH ORDINALITY AS t(x, pos)
    WHERE btrim(x) <> '';
    v_count := coalesce(cardinality(v_labels), 0);

    IF v_count < 2 THEN
        RAISE EXCEPTION 'Add at least two options.';
    END IF;
    IF v_count > 50 THEN
        RAISE EXCEPTION 'A poll can have at most 50 options.';
    END IF;
    IF EXISTS (SELECT 1 FROM unnest(v_labels) AS x WHERE length(x) > 100) THEN
        RAISE EXCEPTION 'Keep each option to 100 characters or fewer.';
    END IF;
    IF (SELECT count(DISTINCT lower(x)) FROM unnest(v_labels) AS x) <> v_count THEN
        RAISE EXCEPTION 'Two of the options are the same.';
    END IF;

    v_seats := CASE v_outcome WHEN 'SW' THEN 1 WHEN 'MW' THEN p_seat_count END;
    IF v_outcome = 'MW' AND (v_seats IS NULL OR v_seats < 2 OR v_seats >= v_count) THEN
        RAISE EXCEPTION 'Choose at least 2 winners, and fewer winners than options.';
    END IF;

    -- Ranking limits by method, matching guidance.js. A limit left out gets the lowest value allowed.
    v_min_low := CASE
        WHEN v_format IN ('CO', 'IC') THEN LEAST(10, v_count)
        WHEN v_format = 'SC' THEN LEAST(GREATEST(10, v_seats + 1), v_count)
        WHEN v_format = 'BO' THEN GREATEST(2, coalesce(v_seats, 1))
        ELSE coalesce(v_seats, 1) + 1 END;
    v_min := coalesce(p_min_depth, v_min_low);
    v_max_low := CASE
        WHEN v_format IN ('IC', 'SC') THEN v_min
        WHEN v_format IN ('BU', 'IT', 'ST') THEN GREATEST(v_count / 2, v_min)
        ELSE v_count END;
    v_depth := coalesce(p_max_depth, v_max_low);
    IF v_min < v_min_low
       OR v_min > (CASE WHEN v_format IN ('CO', 'IC', 'SC') THEN v_count ELSE v_min_low END)
       OR v_depth < v_max_low
       OR v_depth > (CASE WHEN v_format IN ('IC', 'SC') THEN v_min ELSE v_count END) THEN
        RAISE EXCEPTION 'Those ranking limits don''t fit this counting method. Refresh the page and try again.';
    END IF;

    IF p_theme IS NULL OR p_theme NOT IN ('standard', 'centralism', 'managed', 'demokratia', 'consensus') THEN
        RAISE EXCEPTION 'Choose a theme.';
    END IF;

    -- Anyone can create polls, so cap the total to limit spam.
    IF (SELECT count(*) FROM public.polls WHERE created_at > now() - interval '1 hour') >= 60 THEN
        RAISE EXCEPTION 'Too many polls have been created in the last hour. Try again later.';
    END IF;

    -- The first 12 characters of a random UUID are fully random.
    v_share := left(replace(gen_random_uuid()::text, '-', ''), 12) || left(gen_random_uuid()::text, 4);
    v_admin := replace(gen_random_uuid()::text, '-', '');

    INSERT INTO public.polls (title, description, outcome, format, typekey,
                              candidate_count, seat_count, config, access_token, admin_token, theme)
    VALUES (v_title, v_desc, v_outcome, right(p_typekey, 2), p_typekey,
            v_count, v_seats, jsonb_strip_nulls(jsonb_build_object('max_depth', v_depth, 'min_depth', v_min)), v_share, v_admin, p_theme)
    RETURNING id INTO v_poll;

    INSERT INTO public.options (poll_id, label, display_order)
    SELECT v_poll, x, pos::integer
    FROM unnest(v_labels) WITH ORDINALITY AS t(x, pos);

    RETURN jsonb_build_object('share_code', v_share, 'admin_code', v_admin);
END;
$$;

-- What the manage page shows. Never returns names or individual ballots.
CREATE FUNCTION public.get_admin_poll(p_admin_token text)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT jsonb_build_object(
        'title',      p.title,
        'share_code', p.access_token,
        'theme',      p.theme,
        'is_open',    p.status = 'open' AND (p.closes_at IS NULL OR p.closes_at > now()),
        'ballots',    (SELECT count(*) FROM public.ballots b WHERE b.poll_id = p.id))
    FROM public.polls p
    WHERE p.admin_token = p_admin_token;
$$;

-- Close or reopen voting.
CREATE FUNCTION public.set_poll_open(p_admin_token text, p_open boolean)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    UPDATE public.polls
    SET status    = CASE WHEN p_open THEN 'open' ELSE 'closed' END,
        closed_at = CASE WHEN p_open THEN NULL ELSE now() END,
        closes_at = CASE WHEN p_open AND closes_at <= now() THEN NULL ELSE closes_at END
    WHERE admin_token = p_admin_token;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Poll not found.';
    END IF;
    RETURN public.get_admin_poll(p_admin_token);
END;
$$;

-- Permanently delete one poll with its options and ballots.
CREATE FUNCTION public.delete_poll(p_admin_token text)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    DELETE FROM public.polls WHERE admin_token = p_admin_token;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Poll not found.';
    END IF;
    RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.create_poll(text, text, text[], text, integer, integer, integer, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_admin_poll(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_poll_open(text, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.delete_poll(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_poll(text, text, text[], text, integer, integer, integer, text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_admin_poll(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_poll_open(text, boolean) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.delete_poll(text) TO anon, authenticated;

-- Every ballot in a poll, with names, for whoever has its admin code.
CREATE FUNCTION public.get_admin_ballots(p_admin_token text)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
    SELECT jsonb_build_object(
        'title', p.title,
        'theme', p.theme,
        'ballots', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                       'id',           b.id,
                       'name',         b.voter_name,
                       'submitted_at', b.submitted_at,
                       'ranking',      COALESCE((
                           SELECT jsonb_agg(o.label ORDER BY r.rank)
                           FROM public.rankings r
                           JOIN public.options o ON o.id = r.option_id
                           WHERE r.ballot_id = b.id), '[]'::jsonb))
                   ORDER BY b.submitted_at, b.id)
            FROM public.ballots b
            WHERE b.poll_id = p.id), '[]'::jsonb))
    FROM public.polls p
    WHERE p.admin_token = p_admin_token;
$$;

-- Permanently delete one ballot. The admin code must belong to that ballot's poll.
CREATE FUNCTION public.delete_ballot(p_admin_token text, p_ballot_id uuid)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    DELETE FROM public.ballots b
    USING public.polls p
    WHERE b.id = p_ballot_id
      AND p.id = b.poll_id
      AND p.admin_token = p_admin_token;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Ballot not found. It may already be deleted.';
    END IF;
    RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.get_admin_ballots(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.delete_ballot(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_admin_ballots(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.delete_ballot(text, uuid) TO anon, authenticated;

-- Change how a poll looks.
CREATE FUNCTION public.set_poll_theme(p_admin_token text, p_theme text)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    IF p_theme IS NULL OR p_theme NOT IN ('standard', 'centralism', 'managed', 'demokratia', 'consensus') THEN
        RAISE EXCEPTION 'Choose a theme.';
    END IF;
    UPDATE public.polls SET theme = p_theme WHERE admin_token = p_admin_token;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Poll not found.';
    END IF;
    RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.set_poll_theme(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.set_poll_theme(text, text) TO anon, authenticated;
