-- Copy of the live Flex Vote tables and access rules, taken 2026-12-26.
-- To rebuild from scratch, run this file first, then functions.sql.
-- Visitors get no direct access to these tables. They go through
-- the functions in functions.sql instead.

CREATE TABLE public.polls (
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    title text NOT NULL,
    description text,
    outcome character(2) NOT NULL,
    format character(2) NOT NULL,
    typekey character(4) NOT NULL,
    candidate_count integer NOT NULL,
    seat_count integer,
    config jsonb NOT NULL DEFAULT '{}'::jsonb,
    access_token text NOT NULL,
    password_hash text,
    admin_token text,
    created_by uuid,
    status text NOT NULL DEFAULT 'open'::text,
    closes_at timestamp with time zone,
    closed_at timestamp with time zone,
    created_at timestamp with time zone NOT NULL DEFAULT now(),
    theme text NOT NULL DEFAULT 'standard'::text,
    CONSTRAINT theme_valid CHECK ((theme = ANY (ARRAY['standard'::text, 'centralism'::text, 'managed'::text, 'demokratia'::text, 'consensus'::text]))),
    CONSTRAINT polls_access_token_key UNIQUE (access_token),
    CONSTRAINT polls_admin_token_key UNIQUE (admin_token),
    CONSTRAINT polls_pkey PRIMARY KEY (id),
    CONSTRAINT polls_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL,
    CONSTRAINT candidate_count_positive CHECK ((candidate_count >= 0)),
    CONSTRAINT ck_ballot_depth CHECK ((((config ->> 'ballot_depth'::text) IS NULL) OR (((config ->> 'ballot_depth'::text))::integer = candidate_count) OR ((((config ->> 'ballot_depth'::text))::integer >= seat_count) AND (((config ->> 'ballot_depth'::text))::integer <= GREATEST(seat_count, ((candidate_count + 1) / 2)))))),
    CONSTRAINT ck_candidate_gt_seat CHECK ((candidate_count > seat_count)),
    CONSTRAINT ck_tournament_params CHECK (((format <> 'TO'::bpchar) OR ((config ? 'group_count'::text) AND (config ? 'advancers_per_group'::text) AND (((config ->> 'group_count'::text))::integer >= 2) AND ((candidate_count % ((config ->> 'group_count'::text))::integer) = 0) AND ((candidate_count / ((config ->> 'group_count'::text))::integer) >= 2) AND (((config ->> 'advancers_per_group'::text))::integer >= 1) AND (((config ->> 'advancers_per_group'::text))::integer <= ((candidate_count / ((config ->> 'group_count'::text))::integer) - 1)) AND (seat_count IS NOT NULL) AND (seat_count >= 1) AND (seat_count < (((config ->> 'group_count'::text))::integer * ((config ->> 'advancers_per_group'::text))::integer))))),
    CONSTRAINT outcome_valid CHECK ((outcome = ANY (ARRAY['SW'::bpchar, 'MW'::bpchar, 'SO'::bpchar]))),
    CONSTRAINT seats_le_candidates CHECK (((seat_count IS NULL) OR (seat_count <= candidate_count))),
    CONSTRAINT status_valid CHECK ((status = ANY (ARRAY['draft'::text, 'open'::text, 'closed'::text]))),
    CONSTRAINT typekey_matches CHECK (((typekey)::text = ((outcome)::text || (format)::text)))
);
ALTER TABLE public.polls ENABLE ROW LEVEL SECURITY;

CREATE TABLE public.options (
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    poll_id uuid NOT NULL,
    label text NOT NULL,
    display_order integer,
    CONSTRAINT options_pkey PRIMARY KEY (id),
    CONSTRAINT options_poll_id_fkey FOREIGN KEY (poll_id) REFERENCES polls(id) ON DELETE CASCADE
);
ALTER TABLE public.options ENABLE ROW LEVEL SECURITY;

CREATE TABLE public.ballots (
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    poll_id uuid NOT NULL,
    voter_name text,
    submitted_at timestamp with time zone NOT NULL DEFAULT now(),
    CONSTRAINT ballots_pkey PRIMARY KEY (id),
    CONSTRAINT ballots_poll_id_fkey FOREIGN KEY (poll_id) REFERENCES polls(id) ON DELETE CASCADE
);
ALTER TABLE public.ballots ENABLE ROW LEVEL SECURITY;

CREATE TABLE public.rankings (
    ballot_id uuid NOT NULL,
    option_id uuid NOT NULL,
    rank integer NOT NULL,
    CONSTRAINT rankings_unique_rank_per_ballot UNIQUE (ballot_id, rank),
    CONSTRAINT rankings_pkey PRIMARY KEY (ballot_id, option_id),
    CONSTRAINT rankings_ballot_id_fkey FOREIGN KEY (ballot_id) REFERENCES ballots(id) ON DELETE CASCADE,
    CONSTRAINT rankings_option_id_fkey FOREIGN KEY (option_id) REFERENCES options(id) ON DELETE CASCADE,
    CONSTRAINT rank_positive CHECK ((rank >= 1))
);
ALTER TABLE public.rankings ENABLE ROW LEVEL SECURITY;

CREATE TABLE public.binary_votes (
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    poll_id uuid NOT NULL,
    voter_name text,
    choice text NOT NULL,
    submitted_at timestamp with time zone NOT NULL DEFAULT now(),
    CONSTRAINT binary_votes_pkey PRIMARY KEY (id),
    CONSTRAINT binary_votes_poll_id_fkey FOREIGN KEY (poll_id) REFERENCES polls(id) ON DELETE CASCADE,
    CONSTRAINT choice_valid CHECK ((choice = ANY (ARRAY['yes'::text, 'no'::text, 'abstain'::text])))
);
ALTER TABLE public.binary_votes ENABLE ROW LEVEL SECURITY;

CREATE TABLE public.text_responses (
    id uuid NOT NULL DEFAULT gen_random_uuid(),
    poll_id uuid NOT NULL,
    voter_name text,
    response text NOT NULL,
    submitted_at timestamp with time zone NOT NULL DEFAULT now(),
    CONSTRAINT text_responses_pkey PRIMARY KEY (id),
    CONSTRAINT text_responses_poll_id_fkey FOREIGN KEY (poll_id) REFERENCES polls(id) ON DELETE CASCADE
);
ALTER TABLE public.text_responses ENABLE ROW LEVEL SECURITY;

-- Keep the tables closed to visitors.
REVOKE SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public FROM anon, authenticated;

CREATE POLICY ballots_insert_open_poll ON public.ballots FOR INSERT TO public
    WITH CHECK ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = ballots.poll_id) AND (polls.status = 'open'::text)))));

CREATE POLICY ballots_select_own_poll ON public.ballots FOR SELECT TO authenticated
    USING ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = ballots.poll_id) AND (polls.created_by = auth.uid())))));

CREATE POLICY binary_votes_insert_open_poll ON public.binary_votes FOR INSERT TO public
    WITH CHECK ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = binary_votes.poll_id) AND (polls.status = 'open'::text)))));

CREATE POLICY binary_votes_select_own_poll ON public.binary_votes FOR SELECT TO authenticated
    USING ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = binary_votes.poll_id) AND (polls.created_by = auth.uid())))));

CREATE POLICY options_delete_own_poll ON public.options FOR DELETE TO authenticated
    USING ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = options.poll_id) AND (polls.created_by = auth.uid())))));

CREATE POLICY options_insert_own_poll ON public.options FOR INSERT TO authenticated
    WITH CHECK ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = options.poll_id) AND (polls.created_by = auth.uid())))));

CREATE POLICY options_select_all ON public.options FOR SELECT TO public
    USING (true);

CREATE POLICY options_update_own_poll ON public.options FOR UPDATE TO authenticated
    USING ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = options.poll_id) AND (polls.created_by = auth.uid())))))
    WITH CHECK ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = options.poll_id) AND (polls.created_by = auth.uid())))));

CREATE POLICY polls_delete_own ON public.polls FOR DELETE TO authenticated
    USING ((created_by = auth.uid()));

CREATE POLICY polls_insert_own ON public.polls FOR INSERT TO authenticated
    WITH CHECK ((created_by = auth.uid()));

CREATE POLICY polls_select_all ON public.polls FOR SELECT TO public
    USING (true);

CREATE POLICY polls_update_own ON public.polls FOR UPDATE TO authenticated
    USING ((created_by = auth.uid()))
    WITH CHECK ((created_by = auth.uid()));

CREATE POLICY rankings_insert_open_poll ON public.rankings FOR INSERT TO public
    WITH CHECK ((EXISTS ( SELECT 1
   FROM (ballots
     JOIN polls ON ((polls.id = ballots.poll_id)))
  WHERE ((ballots.id = rankings.ballot_id) AND (polls.status = 'open'::text)))));

CREATE POLICY rankings_select_own_poll ON public.rankings FOR SELECT TO authenticated
    USING ((EXISTS ( SELECT 1
   FROM (ballots
     JOIN polls ON ((polls.id = ballots.poll_id)))
  WHERE ((ballots.id = rankings.ballot_id) AND (polls.created_by = auth.uid())))));

CREATE POLICY text_responses_insert_open_poll ON public.text_responses FOR INSERT TO public
    WITH CHECK ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = text_responses.poll_id) AND (polls.status = 'open'::text)))));

CREATE POLICY text_responses_select_flexible ON public.text_responses FOR SELECT TO public
    USING ((EXISTS ( SELECT 1
   FROM polls
  WHERE ((polls.id = text_responses.poll_id) AND (((polls.config ->> 'responses_public'::text) = 'true'::text) OR (polls.created_by = auth.uid()))))));
