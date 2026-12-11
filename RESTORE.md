# Good Pastures Crew: bringing it back

The app is one page (`index.html`) plus a free Supabase database. The site was
taken offline in December 2026. Everything needed to run it again is in this repo.
None of the old data (people, codes, time off, eggs, animal logs) is saved here,
so it starts fresh.

## 1. Make the database (about 5 minutes)

1. Go to [supabase.com](https://supabase.com), sign in, and click **New project**.
   The free plan is fine. Pick any name and region, and save the database password somewhere.
2. When it's ready, open **SQL Editor**, paste in all of [`supabase/schema.sql`](supabase/schema.sql), and click **Run**.
   This creates the tables, the sign-in rules and the starting animals.
3. Still in the SQL Editor, add the boss with a 4-digit code of your choosing, and run it:

   ```sql
   insert into public.crew(name, pin, boss) values ('Brooke', '1234', true);
   ```

   She can add everyone else, and the holidays, from inside the app.

## 2. Point the app at the new database

1. In Supabase, open **Project Settings → API Keys** (or click **Connect**) and copy:
   - the **Project URL** (looks like `https://abcdefgh.supabase.co`)
   - the **publishable key** (starts with `sb_publishable_`)
2. In `index.html`, replace these two lines near the top of the script with the new values:

   ```js
   const SUPABASE_URL = 'https://....supabase.co';
   const SUPABASE_KEY = 'sb_publishable_...';
   ```

   The publishable key is meant to be public. The database only answers to a valid 4-digit code.

## 3. Put the site back up

1. Commit and push the change to `main`.
2. On GitHub, open the repo's **Settings → Pages**. Under **Build and deployment**, pick
   **Deploy from a branch**, then branch `main` and folder `/ (root)`, and click **Save**.
3. After a minute or two it's live at `https://calebdickerson.github.io/good-pastures/`.

## Notes

- A free Supabase project pauses itself after about a week with no use. Unpause it from the
  Supabase dashboard if that happens.
- The old project (`good-pastures-crew`) was paused in December 2026. If it still shows in
  Supabase, you can just **Restore** it and skip steps 1 and 2: the old data comes back too, and
  `index.html` already points at it. Then do step 3.
