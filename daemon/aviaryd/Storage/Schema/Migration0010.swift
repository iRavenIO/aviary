/// Migration 10 (first test fixes, point 20, design C72): memory links and memory proposals.
///
/// - `memory_links`: one row per member of a link. A member is a pair of project and agent, or
///   a project for all agents (`agentId = '*'`, also agents that have not run there yet). The
///   rows of one `linkId` make one link, and a link owns one notebook on the Mac
///   (`<data>/memory/<link-id>/`). A member row goes with its project.
/// - `memory_proposals`: a change to one notebook file that an ended run offers. Nothing changes
///   a notebook without the person's approval. `baseHash` is the sha256 of the notebook file
///   when the proposal was made (empty when the file did not exist), so an approval of a
///   notebook that changed since is refused. `previousText` keeps the file as it was before an
///   approval, for Undo. A proposal goes with its run, and with its link when the link's last
///   member row goes.
///
/// No existing row changes.
public enum Migration0010 {
    public static let version = 10

    public static let sql = """
        CREATE TABLE memory_links (
            linkId TEXT NOT NULL CHECK (linkId GLOB 'mlink_*'),
            projectId TEXT NOT NULL REFERENCES projects (id) ON DELETE CASCADE,
            agentId TEXT NOT NULL CHECK (length(agentId) BETWEEN 1 AND 64),
            createdAt INTEGER NOT NULL,
            PRIMARY KEY (linkId, projectId, agentId)
        );
        CREATE INDEX memory_links_projectId ON memory_links (projectId);

        CREATE TABLE memory_proposals (
            id TEXT NOT NULL PRIMARY KEY CHECK (id GLOB 'mprop_*'),
            linkId TEXT NOT NULL CHECK (linkId GLOB 'mlink_*'),
            runId TEXT NOT NULL REFERENCES runs (id) ON DELETE CASCADE,
            projectId TEXT NOT NULL,
            agentId TEXT NOT NULL,
            path TEXT NOT NULL CHECK (
                length(path) BETWEEN 1 AND 128
                AND path NOT GLOB '*/*'
                AND path NOT GLOB '.*'),
            baseHash TEXT NOT NULL,
            text TEXT NOT NULL CHECK (length(CAST(text AS BLOB)) <= 65536),
            textHash TEXT NOT NULL,
            tokenLike INTEGER NOT NULL CHECK (tokenLike IN (0, 1)),
            state TEXT NOT NULL CHECK (state IN ('open', 'approved', 'discarded')),
            previousText TEXT,
            createdAt INTEGER NOT NULL,
            decidedAt INTEGER
        );
        CREATE INDEX memory_proposals_linkId_state ON memory_proposals (linkId, state);

        CREATE TRIGGER memory_links_last_member_gone AFTER DELETE ON memory_links
        WHEN NOT EXISTS (SELECT 1 FROM memory_links WHERE linkId = OLD.linkId)
        BEGIN
            DELETE FROM memory_proposals WHERE linkId = OLD.linkId;
        END;
        """
}
