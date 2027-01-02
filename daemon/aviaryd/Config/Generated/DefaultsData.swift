// The text of shared/defaults/defaults.json. After a change of that file run
// AVIARY_WRITE_VECTORS=1 swift test --filter '^AviaryConfigTests\.DefaultsVectorTests/'

enum DefaultsData {
    static let json = #"""
        {
          "tree": {
            "app": {"launchAtLogin": true, "menuBarIcon": true, "terminalApp": "terminal", "banner": true, "unlockMinutes": 5},
            "run": {
              "profile": "open-network",
              "filesystem": {
                "mode": "isolated",
                "direct": {"snapshot": true},
                "vmLocal": [
                  "node_modules",
                  ".venv",
                  "venv",
                  "target",
                  ".gradle",
                  "DerivedData",
                  "__pycache__",
                  ".pytest_cache"
                ],
                "volumes": [],
                "syncFromMac": true
              },
              "guest": {"user": "agent"},
              "network": {
                "mode": "open",
                "deny": [],
                "tlsPassthrough": [],
                "allowPrivate": [],
                "blockAddresses": [],
                "blockCountries": ["KP"],
                "quic": false,
                "recordBodies": true,
                "registry": {"cooldownDays": 7, "installScripts": false}
              },
              "ports": [],
              "changes": {
                "apply": "manual",
                "review": "run-end",
                "openReviewWindow": true,
                "protectedDefaults": true,
                "limits": {"maxFiles": 200, "maxBytes": "20 MB", "maxDeletions": 50, "maxDeletionPercent": 20}
              },
              "vm": {"profile": "standard"},
              "agent": {"skipPermissions": true, "importSettings": false},
              "context": {"sift": "off"},
              "keepRunning": false,
              "restart": "after-restart"
            },
            "image": {
              "os": "linux",
              "disk": "100GB",
              "rosetta": false,
              "build": {"network": {"mode": "allowlist"}}
            },
            "images": {
              "autoRebuild": true,
              "maxAgeDays": 14,
              "keepVersions": 2,
              "concurrentBuilds": 1,
              "containerCacheLimitGiB": 20,
              "sessionIdleMinutes": 120
            },
            "vm": {
              "profiles": {
                "small": {"cpus": 2, "memory": "4GB"},
                "standard": {"cpus": 4, "memory": "computed"},
                "large": {"cpus": 8, "memory": "24GB"}
              },
              "memoryBudgetPercent": 75,
              "standbyIdleSeconds": 60,
              "freeSpacePauseGB": 2,
              "freeSpaceStartGB": 5,
              "warm": {"linux": 1, "macos": 0}
            },
            "security": {"terminalFilter": true, "canaries": true, "pauseOnCanary": true},
            "storage": {
              "root": "~/Library/Application Support/Aviary",
              "keepRunsDays": 0,
              "bodyRetentionDays": 30,
              "workspaceRetentionDays": 7,
              "undoRetentionDays": 30
            },
            "agents": {"claude-code": {"enabled": true}, "codex": {"enabled": true}, "droid": {"enabled": true}},
            "advanced": {"logLevel": "info", "keepVM": false},
            "features": {
              "browser": true,
              "containers": true,
              "desktopSSH": true,
              "memory": true,
              "contextFiles": true,
              "customImages": true
            },
            "access": {
              "kinds": ["host", "port", "folder", "root", "ssh", "path", "key"],
              "answers": ["once", "session", "project"],
              "answerTimeoutSeconds": 120
            },
            "integrations": {"trace": "off"},
            "log": {"heartbeatSeconds": 60, "sealPolicy": "hybrid"},
            "desktop": {"idleMinutes": 30}
          },
          "standardMemory": {"ceilingGB": 12, "tenthsOfPhysical": 4},
          "profiles": {
            "strict": {"filesystem": "isolated", "network": "allowlist", "user": "agent", "apply": "manual"},
            "open-network": {"filesystem": "isolated", "network": "open", "user": "agent", "apply": "manual"},
            "direct": {"filesystem": "direct", "network": "open", "user": "agent"},
            "full-access": {"filesystem": "direct", "network": "open", "user": "root"}
          },
          "v1": {
            "bundledAgents": ["claude-code", "codex"],
            "overlay": [
              {
                "key": "vm.warm.linux",
                "value": 0,
                "gateRule": "warm-linux",
                "source": "Images (warm VMs)"
              },
              {
                "key": "security.canaries",
                "value": false,
                "gateRule": "canaries",
                "source": "Record (canary files)"
              },
              {
                "key": "security.pauseOnCanary",
                "value": false,
                "gateRule": "pause-on-canary",
                "source": "Record (monitor pause rules)"
              },
              {
                "key": "agents.droid.enabled",
                "value": false,
                "gateRule": "agent-enabled",
                "source": "Agents (Claude Code and Codex only)"
              },
              {
                "key": "run.network.registry.cooldownDays",
                "value": 0,
                "gateRule": "registry-cooldown",
                "source": "Supply chain (package cooldown)"
              },
              {
                "key": "run.network.registry.installScripts",
                "value": true,
                "gateRule": "registry-install-scripts",
                "source": "Supply chain (install scripts are not blocked)"
              },
              {
                "key": "run.changes.limits",
                "value": {},
                "gateRule": "apply-limits",
                "source": "Change handling (limits of automatic apply)"
              }
            ]
          },
          "protected": [
            {
              "group": "agent and editor configuration",
              "directMountOnly": false,
              "patterns": [
                "CLAUDE.md",
                "AGENTS.md",
                ".claude/**",
                ".codex/**",
                ".factory/**",
                ".mcp.json",
                ".cursor/**",
                ".vscode/**",
                ".idea/**",
                ".zed/**"
              ]
            },
            {
              "group": "git and CI",
              "directMountOnly": false,
              "patterns": [
                ".gitattributes",
                ".gitmodules",
                ".github/workflows/**",
                ".gitlab-ci.yml",
                ".circleci/**",
                "Jenkinsfile",
                ".buildkite/**",
                ".husky/**",
                ".pre-commit-config.yaml",
                "lefthook.yml"
              ]
            },
            {
              "group": "git and CI",
              "directMountOnly": true,
              "patterns": [".git/hooks/**", ".git/config"]
            },
            {
              "group": "build and run",
              "directMountOnly": false,
              "patterns": [
                "package.json",
                "Makefile",
                "*.mk",
                "justfile",
                "Taskfile.yml",
                ".envrc",
                "setup.py",
                "pyproject.toml",
                "build.gradle*",
                "settings.gradle*",
                "Podfile",
                "Package.swift",
                "*.pbxproj",
                "*.xcscheme",
                "Dockerfile*",
                "docker-compose*.yml",
                "compose*.yml"
              ]
            },
            {
              "group": "dependency locks",
              "directMountOnly": false,
              "patterns": [
                "package-lock.json",
                "pnpm-lock.yaml",
                "yarn.lock",
                "bun.lock*",
                "Cargo.lock",
                "uv.lock",
                "poetry.lock",
                "Pipfile.lock",
                "Gemfile.lock",
                "go.sum",
                "Package.resolved",
                "Podfile.lock"
              ]
            }
          ],
          "excludes": [
            {"pattern": ".env"},
            {"pattern": ".env.*", "exceptions": [".env.example", ".env.sample", ".env.template"]},
            {"pattern": "*.pem"},
            {"pattern": "*.key"},
            {"pattern": "*.p12"},
            {"pattern": "*.pfx"},
            {"pattern": "*.jks"},
            {"pattern": "*.keystore"},
            {"pattern": "id_rsa*"},
            {"pattern": "id_ecdsa*"},
            {"pattern": "id_ed25519*"},
            {"pattern": ".netrc"},
            {"pattern": ".git-credentials"},
            {"pattern": ".npmrc", "onlyWithAuthToken": true},
            {"pattern": ".pypirc", "onlyWithAuthToken": true},
            {"pattern": ".yarnrc.yml", "onlyWithAuthToken": true}
          ]
        }
        """#
}
