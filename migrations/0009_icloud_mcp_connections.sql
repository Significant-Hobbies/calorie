-- An MCP account is pinned to one private CloudKit user. Only encrypted,
-- rotating Apple session credentials are retained, never journal records.
CREATE TABLE mcp_icloud_connections (
    subject TEXT PRIMARY KEY,
    cloudkit_owner TEXT NOT NULL UNIQUE,
    encrypted_token TEXT,
    lease_id TEXT,
    lease_until INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE mcp_icloud_pairings (
    ticket_hash TEXT PRIMARY KEY,
    subject TEXT NOT NULL UNIQUE,
    expires_at INTEGER NOT NULL,
    browser_hash TEXT UNIQUE,
    google_verified INTEGER NOT NULL DEFAULT 0 CHECK (google_verified IN (0, 1)),
    pending_apple_owner TEXT,
    pending_apple_token TEXT,
    confirmation_hash TEXT
);

CREATE INDEX mcp_icloud_pairings_expiry ON mcp_icloud_pairings(expires_at);

CREATE TRIGGER mcp_icloud_google_account_deleted
AFTER DELETE ON account WHEN OLD.providerId = 'google'
BEGIN
    DELETE FROM mcp_icloud_connections WHERE subject = OLD.accountId;
    DELETE FROM mcp_icloud_pairings WHERE subject = OLD.accountId;
END;
