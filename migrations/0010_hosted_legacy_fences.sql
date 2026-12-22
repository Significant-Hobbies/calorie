-- Durable fence for the retired product-hosted iCloud MCP endpoint. It also
-- prevents an older Worker deployment from claiming a legacy Apple session.
CREATE TABLE mcp_icloud_hosted_fences (
    subject TEXT PRIMARY KEY NOT NULL,
    created_at INTEGER NOT NULL
);

CREATE TRIGGER mcp_icloud_fenced_connection_insert
BEFORE INSERT ON mcp_icloud_connections
WHEN EXISTS (SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = NEW.subject)
BEGIN
    SELECT RAISE(ABORT, 'hosted_journal_authority');
END;

CREATE TRIGGER mcp_icloud_fenced_connection_update
BEFORE UPDATE ON mcp_icloud_connections
WHEN EXISTS (SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = NEW.subject OR subject = OLD.subject)
BEGIN
    SELECT RAISE(ABORT, 'hosted_journal_authority');
END;

CREATE TRIGGER mcp_icloud_fenced_pairing_insert
BEFORE INSERT ON mcp_icloud_pairings
WHEN EXISTS (SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = NEW.subject)
BEGIN
    SELECT RAISE(ABORT, 'hosted_journal_authority');
END;

CREATE TRIGGER mcp_icloud_fenced_pairing_update
BEFORE UPDATE ON mcp_icloud_pairings
WHEN EXISTS (SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = NEW.subject OR subject = OLD.subject)
BEGIN
    SELECT RAISE(ABORT, 'hosted_journal_authority');
END;
