-- Microsoft (Outlook) and iCloud Mail accounts next to Gmail.

-- Which service the account is on: 'google' | 'microsoft' | 'icloud'.
-- refresh_token keeps holding the sealed secret for every provider: the Google or Microsoft refresh token,
-- or the iCloud app-specific password (AES-GCM, never plain).
ALTER TABLE accounts ADD COLUMN provider TEXT NOT NULL DEFAULT 'google';

-- Microsoft Graph change notification subscription.
ALTER TABLE accounts ADD COLUMN ms_subscription_id TEXT;
ALTER TABLE accounts ADD COLUMN ms_subscription_expires INTEGER;   -- ms since epoch
ALTER TABLE accounts ADD COLUMN ms_client_state_hash TEXT;         -- SHA-256 (hex) of the clientState; the value itself is never stored
CREATE UNIQUE INDEX accounts_ms_subscription ON accounts(ms_subscription_id) WHERE ms_subscription_id IS NOT NULL;

-- iCloud IMAP poll baseline.
ALTER TABLE accounts ADD COLUMN imap_uidnext INTEGER;
ALTER TABLE accounts ADD COLUMN imap_uidvalidity INTEGER;
ALTER TABLE accounts ADD COLUMN failures INTEGER NOT NULL DEFAULT 0;  -- consecutive iCloud LOGIN refusals

CREATE INDEX accounts_provider ON accounts(provider, status);

-- What the phone says each account is, so the status reply has a provider before the account is connected.
-- NULL = not said (treated as 'google').
ALTER TABLE device_accounts ADD COLUMN provider TEXT;
