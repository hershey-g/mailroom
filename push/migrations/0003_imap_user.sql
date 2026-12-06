-- iCloud IMAP user name that worked last: the full address, or for @icloud.com, @me.com and @mac.com
-- addresses the name part, which some accounts need. Tried first on the next poll so a working account never
-- spends a refused LOGIN every minute. Not a secret (it comes from the address). NULL = not known yet.
ALTER TABLE accounts ADD COLUMN imap_user TEXT;
