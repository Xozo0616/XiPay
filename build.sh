#!/bin/sh
# Writes public/config.js from environment variables (used by Render at build time).
set -e
: "${SUPABASE_URL:?Set SUPABASE_URL}"
: "${SUPABASE_ANON_KEY:?Set SUPABASE_ANON_KEY}"
printf 'window.XIPAY={url:"%s",key:"%s"};\n' "$SUPABASE_URL" "$SUPABASE_ANON_KEY" > public/config.js
echo "public/config.js written"
