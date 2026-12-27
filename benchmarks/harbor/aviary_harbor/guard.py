"""What keeps telemetry and paid models out of a benchmark job.

Nothing here can be switched off by an option or a variable. The gates that call a paid model
are not built, and only a person starts them.
"""

import os
from collections.abc import Mapping

# Harbor reads the first at the moment it would send an event. The second keeps LiteLLM, which
# Harbor uses for prices, from fetching its price list.
FIXED_VARIABLES = {"HARBOR_TELEMETRY": "off", "LITELLM_LOCAL_MODEL_COST_MAP": "True"}

# Model services whose hosts a run refuses. A run's gateway would otherwise add the sign-in of
# the agent to a request from the container.
MODEL_HOSTS = (
    "anthropic.com",
    "*.anthropic.com",
    "claude.ai",
    "*.claude.ai",
    "claude.com",
    "*.claude.com",
    "openai.com",
    "*.openai.com",
    "chatgpt.com",
    "*.chatgpt.com",
    "generativelanguage.googleapis.com",
    "openrouter.ai",
    "*.openrouter.ai",
)

_CREDENTIAL_ENDINGS = ("_API_KEY", "_AUTH_TOKEN", "_OAUTH_TOKEN", "_ACCESS_TOKEN", "_SECRET_KEY")
_CREDENTIAL_NAMES = {"ANTHROPIC_CUSTOM_HEADERS", "CODEX_AUTH_JSON_PATH", "AWS_ACCESS_KEY_ID"}


def turn_telemetry_off() -> None:
    """Sets the fixed variables of this process, whatever they held before."""
    os.environ.update(FIXED_VARIABLES)


def require_telemetry_off() -> None:
    """Sets the variables and asks Harbor itself whether it took them."""
    turn_telemetry_off()
    from harbor import telemetry

    if not telemetry._telemetry_disabled():
        raise RuntimeError("Harbor's telemetry could not be turned off. Nothing was started.")


def refuse_credentials(env: Mapping[str, str] | None) -> None:
    """Refuses variables that carry a sign-in. The message has the name only, never the value."""
    for name in env or {}:
        upper = name.upper()
        if upper in _CREDENTIAL_NAMES or upper.endswith(_CREDENTIAL_ENDINGS):
            raise ValueError(
                f"The variable {name!r} looks like a sign-in. This place starts no trial that "
                "calls a paid model."
            )
