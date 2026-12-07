# Ăn't — GitHub Pages deployment

This repository contains the static front end for Ăn't and the SQL needed to configure its Supabase real-time room backend.

## 1. Configure Supabase first

1. Create or open a Supabase project.
2. In **Supabase Dashboard → SQL Editor**, run the complete `supabase-setup.sql` file.
3. Open `index.html` and locate `ROOM_BACKEND` near the bottom of the file.
4. Replace the placeholder values with your Supabase **Project URL** and **anon/public key**.
5. Never put a Supabase `service_role` key in this file or in a public GitHub repository.

The website cannot synchronize participants between devices until this setup is complete.

## 2. Publish with GitHub Pages\n\nThis repository includes `.github/workflows/pages.yml`. Pushing to `main` automatically publishes the root folder to GitHub Pages using GitHub Actions. You can also run the workflow manually from the **Actions** tab.

1. Create a GitHub repository. For the simplest free Pages setup, make it **Public**.
2. Upload the contents of this folder to the repository's root. `index.html` must be at the root, not inside another folder.
3. In the repository, open **Settings → Pages**.
4. Under **Build and deployment**, choose **Deploy from a branch**.
5. Choose branch `main` and folder `/ (root)`, then save.
6. Wait for GitHub Pages to finish publishing. The site URL will look like `https://YOUR-USERNAME.github.io/REPOSITORY-NAME/`.
7. Open that HTTPS URL and test creating a room, then scan the QR code from a second phone.

GitHub Pages serves the front end only. Supabase remains responsible for room data, participant joins, voting and live updates.

## 3. Assets

The source HTML references `./assets/chikpanzee-dance.gif` on the two waiting screens. That GIF was not included with the supplied files. Add your original GIF at `assets/chikpanzee-dance.gif` before publishing, or remove/replace those two image references in `index.html`.

## 4. Notes

- The QR code embeds the current hosted page URL plus the room code, so it works with a GitHub Pages project URL (including its repository subpath).
- Use the published `https://` URL; do not test cross-device rooms through `file://`.
- Room synchronization needs the configured Supabase project and SQL schema.
- The included Supabase anon/public key is intended for browser use, but database access is governed by the SQL security policies. Never expose a service-role key.