# flexvote
Sickass democracy app


Friends open a link, rank the options and see who wins. The pages are plain
HTML, CSS and JavaScript on GitHub Pages. Polls, ballots and all the vote
counting live in Supabase.

## Links

- Vote: `https://jhelling4.github.io/flexvote/#/p/SHARE-CODE`
- Results: `https://jhelling4.github.io/flexvote/#/p/SHARE-CODE/results`

- Make a poll: `https://jhelling4.github.io/flexvote/#/new`
- Manage a poll: `https://jhelling4.github.io/flexvote/#/a/ADMIN-CODE`

The share code is the poll's `access_token` in the `polls` table. Anyone with
it can vote and see the results. The admin code is the poll's `admin_token`.
Anyone with it can see and delete ballots, including the names on them, and
close, reopen or delete the poll.

## Files

- `app.js`: the pages
- `methods.js`: names and explanations for each counting method
- `themes.js` and `themes.css`: the look of each poll theme
- `guidance.js`: method descriptions, ranking limits and voter instructions
- `manifest.webmanifest`, `install.js` and `icons/`: installing the site as an app
- `config.js`: the Supabase address and public key
- `supabase/`: a copy of the database tables, rules and functions
- `.github/workflows/keep-alive.yml`: stops the free Supabase project pausing

## Keep out of this repo

It's public, so don't add ballot CSVs, share or admin codes, or a Supabase secret or
`service_role` key.

## Try it on your computer

Run `python3 -m http.server` in this folder, then open http://localhost:8000.
