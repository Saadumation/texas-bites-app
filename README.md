# Texas Bites – Online Ordering & Rewards

A single-page web app (`index.html`) backed by Supabase.

## What's where
- `index.html` – the whole app: menu, cart, checkout, rewards, order tracking, staff/kitchen screen.
- `supabase/001_texas_bites.sql` – database schema and server functions.
- `supabase/002_seed.sql` – menu, options, flavors, rewards and member levels.

## Backend
- Supabase project: **ai-autopilot** (shared because the free plan allows only 2 projects).
  Everything lives in its own private schema `texas_bites`; the app only calls the `tb_*` functions.
  To move to a dedicated project later, run both SQL files there and change `SUPABASE_URL` / `SUPABASE_KEY` at the top of the script in `index.html`.
- The server sets every price, checks points, sold-out items and PINs. The browser can't change prices or points.
- The kitchen screen and customer order status refresh every 5 seconds.

## Editing the menu or prices
Use the Supabase dashboard → Table Editor → schema `texas_bites` → `menu_items`, `mods`, `rewards`, `tiers`, `settings` (tax rate, points per $1, sign-up bonus).
Changes show up in the app within ~5 seconds.

## Photos
Staff tab → unlock → Store controls → **Add photo** next to each item (works with a phone camera).
Photos are cropped to 4:3 and compressed on the device before upload. You can also **Paste link** to an https image.

## Business hours
Staff tab → **Business hours**: opening and closing time for each day (a closing time earlier than the opening time means you close after midnight, e.g. 7:00 PM – 12:00 AM). Add holidays under **Closed dates**.
- Online orders stop 15 minutes before closing (adjustable).
- Before opening, customers can order ahead for a pickup time; when closed for the day they see when you open next.
- Pickup times are checked by the server, so they can't be faked.

## Spam protection
Staff tab → **Spam protection** (all adjustable):
- Max 3 orders in progress per phone number, max 5 orders per phone per hour
- Max 6 orders per device/network per 10 minutes, max 5 Rewards sign-ups per device per hour
- Pay-at-pickup orders capped at $150 ("please call the store")
- **Block this number** on any guest order card; manage the list under Blocked numbers.

## Deals
Staff tab → Deals → **+ New deal**. Types: $ off, % off, free item (when it's in the order), bonus points (members).
Choose who gets it (everyone / members / members who haven't ordered in 3+ weeks), optional days and dates.
Deals show on the menu and apply automatically at checkout: the single best discount plus the best points bonus.

## Text-message marketing
- Customers opt in with an **unticked** box when joining Rewards (or later on the Rewards page). The exact wording they
  agreed to and the time are saved with each opt-in.
- Staff tab → **Download opted-in list (CSV)**, then upload it to a texting service (SimpleTexting, Textedly, Twilio…).
- Only text people on that list, keep to the frequency in the wording (up to 8/month), and honor STOP replies
  (texting services do this automatically). The wording lives in `texas_bites.settings.sms_consent_text`.

## Hosting
`index.html` is a static file: host it on Netlify, Vercel, Cloudflare Pages or GitHub Pages (drag-and-drop works on Netlify).

## Before launch
- Change the staff PIN (Staff tab → Change staff PIN).
- Set real prices for options, drinks and the meal upgrade.
- Add online card payment (Stripe/Square) if wanted.
- Consider SMS verification for Rewards sign-up (customers currently use phone + 4-digit PIN).
