/// Bundled scripts embedded at compile time.
pub const SCRIPTS: &[(&str, &str)] = &[
    (
        "claude-codex-supervisor",
        include_str!("scripts/bundled/claude-codex-supervisor.sh"),
    ),
    ("confess", include_str!("scripts/bundled/confess.sh")),
    ("debate", include_str!("scripts/bundled/debate.sh")),
    ("fatcow", include_str!("scripts/bundled/fatcow.sh")),
];
