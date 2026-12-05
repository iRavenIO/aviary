/// Migration 8 (premium plan, phase E): custom images, the golden images a person prepares by
/// hand in a session VM, and the choice of image per project and agent.
///
/// - `custom_images`: one row per version `v0.MINOR.PATCH` of a project and agent. `major` is
///   reserved and always 0; a version is never `v0.0.0`. The tag is checked again here so a
///   client that slips past the daemon's check still cannot store a path-like tag.
/// - `custom_image_choices`: which custom image a run of a project and agent uses. No row means
///   `newest`.
/// - Base images stored before images carried an agent get the one agent of that time,
///   `claude-code`. The update changes nothing when no such row exists.
///
/// The `images.kind` and `vms.kind` CHECKs are not changed: SQLite cannot change a CHECK in
/// place, and a session VM is a `build` row.
public enum Migration0008 {
    public static let version = 8

    public static let sql = """
        CREATE TABLE custom_images (
            id TEXT NOT NULL PRIMARY KEY CHECK (id GLOB 'cimg_*'),
            projectId TEXT NOT NULL REFERENCES projects (id),
            projectPath TEXT NOT NULL CHECK (length(projectPath) > 0),
            agentId TEXT NOT NULL CHECK (length(agentId) > 0),
            guest TEXT NOT NULL CHECK (guest IN ('linux')),
            baseImageId TEXT NOT NULL,
            sourceImageId TEXT,
            major INTEGER NOT NULL CHECK (major = 0),
            minor INTEGER NOT NULL CHECK (minor >= 0),
            patch INTEGER NOT NULL CHECK (patch >= 0),
            tag TEXT CHECK (tag IS NULL OR (
                length(tag) BETWEEN 1 AND 32
                AND tag GLOB '[a-z0-9]*'
                AND tag NOT GLOB '*[^a-z0-9._-]*'
                AND instr(tag, '..') = 0)),
            digest TEXT NOT NULL,
            sizeBytes INTEGER NOT NULL CHECK (sizeBytes >= 0),
            path TEXT NOT NULL,
            state TEXT NOT NULL CHECK (state IN ('ready', 'deleting')),
            createdAt INTEGER NOT NULL,
            buildId TEXT NOT NULL,
            manifest TEXT,
            CHECK (minor > 0 OR patch > 0),
            UNIQUE (projectId, agentId, major, minor, patch)
        );
        CREATE INDEX custom_images_projectId_agentId_tag ON custom_images (projectId, agentId, tag);

        CREATE TABLE custom_image_choices (
            projectId TEXT NOT NULL REFERENCES projects (id),
            agentId TEXT NOT NULL,
            choice TEXT NOT NULL CHECK (choice IN ('newest', 'none') OR choice GLOB 'tag:?*'),
            PRIMARY KEY (projectId, agentId)
        );

        UPDATE images SET agentId = 'claude-code' WHERE kind = 'base' AND agentId IS NULL;
        """
}
