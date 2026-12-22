-- A hosted authority must be erased (or a staged migration cancelled) before
-- the corresponding historical Google account can be unlinked/deleted.
ALTER TABLE mcp_icloud_hosted_fences ADD COLUMN migration_id TEXT;
ALTER TABLE mcp_icloud_hosted_fences ADD COLUMN authority_epoch TEXT;
ALTER TABLE mcp_icloud_hosted_fences ADD COLUMN hosted_retired_at INTEGER;

CREATE TRIGGER mcp_icloud_hosted_account_delete
BEFORE DELETE ON account
WHEN OLD.providerId = 'google' AND EXISTS (
    SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = OLD.accountId AND hosted_retired_at IS NULL
)
BEGIN
    SELECT RAISE(ABORT, 'hosted_journal_erase_required');
END;

CREATE TRIGGER mcp_icloud_hosted_account_reassign
BEFORE UPDATE OF accountId, providerId, userId ON account
WHEN OLD.providerId = 'google' AND (NEW.accountId != OLD.accountId OR NEW.providerId != OLD.providerId OR NEW.userId != OLD.userId)
AND EXISTS (
    SELECT 1 FROM mcp_icloud_hosted_fences WHERE subject = OLD.accountId AND hosted_retired_at IS NULL
)
BEGIN
    SELECT RAISE(ABORT, 'hosted_journal_erase_required');
END;
