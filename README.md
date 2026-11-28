# xipay – deploy guide (Supabase + Render)

```
xipay-deploy/
├─ public/index.html     the app (static site)
├─ supabase/schema.sql   tables, security rules, payment functions
├─ build.sh              creates public/config.js from env vars
└─ render.yaml           Render static-site config
```

## 1. Supabase
1. Create a project at supabase.com.
2. SQL Editor → New query → paste `supabase/schema.sql` → Run.
3. Authentication → Providers → Email is on. For quick testing turn **Confirm email** off
   (Authentication → Sign In / Providers → Email). Leave it on for production.
4. Project Settings → API: copy the **Project URL** and the **anon public** key.
   Never use the `service_role` key in this app.

## 2. Render
1. Push this folder to a GitHub repo.
2. Render → New → Blueprint (or Static Site) → pick the repo.
3. Set env vars `SUPABASE_URL` and `SUPABASE_ANON_KEY`. Build command is `sh build.sh`, publish directory `public`.
4. Deploy, then in Supabase → Authentication → URL Configuration set **Site URL** to your Render URL.

## 3. Run locally
```
SUPABASE_URL=... SUPABASE_ANON_KEY=... sh build.sh
cd public && python3 -m http.server 8000
```

## Giving a test user money
There is no self top-up, so wallets start at ₹0. Seed funds from the Supabase SQL Editor:
```sql
update public.profiles set balance = 1000 where phone = '9XXXXXXXXX';
```
Find numbers with `select name, phone from public.profiles;`.

## How security works
- Balances, PINs and transactions can only change through the `send_money` and `set_pin` database functions.
- The PIN is hashed with bcrypt; 5 wrong tries lock payments for 15 minutes.
- Row Level Security means each user can read only their own data.
- This is a demo wallet. Real money movement needs a licensed payments provider and KYC.
