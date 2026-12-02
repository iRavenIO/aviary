/// Migration 2 (M3 rulings G6, G14): the kind of a credential slot and the placeholder prefix
/// it shows to the agent, as columns of `credentials`.
///
/// Before this migration the kind was read from `header` and `format` alone (basic auth was
/// stored as `authorization` and `Basic {secret}`). Existing rows keep their meaning: a row with
/// exactly that pair becomes `basic`, every other row `header`. Every existing row gets the
/// default placeholder prefix `avx_ph_` (ruling G6).
public enum Migration0002 {
    public static let version = 2

    /// The kinds the `kind` column holds.
    public static let kinds = ["header", "basic"]

    /// The placeholder prefix of a row made before this migration (ruling G6).
    public static let defaultPlaceholderPrefix = "avx_ph_"

    public static let sql = """
        ALTER TABLE credentials ADD COLUMN kind TEXT NOT NULL DEFAULT 'header'
            CHECK (kind IN ('header', 'basic'));
        ALTER TABLE credentials ADD COLUMN placeholderPrefix TEXT NOT NULL DEFAULT 'avx_ph_';
        UPDATE credentials SET kind = 'basic'
            WHERE header = 'authorization' AND format = 'Basic {secret}';
        """
}
