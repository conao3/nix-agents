{ pkgs, agentsLib, ... }:
{
  home = {
    username = "example";
    homeDirectory = if pkgs.stdenv.hostPlatform.isDarwin then "/Users/example" else "/home/example";
    stateVersion = "25.11";
  };

  programs.agents = {
    enable = true;
    instructions = pkgs.writeText "AGENTS.md" "Shared instructions for every agent.\n";
    warningsFile = ".agents/warnings.log";
    common = {
      dir = ".agents/common";
      instructionsFile = "SHARED_AGENTS.md";
      ensureFiles = [ "MEMORY.md" ];
      directories = [ "notes" ];
    };

    types = {
      claude = {
        executable = "${pkgs.hello}/bin/hello";
        envVar = "CLAUDE_CONFIG_DIR";
        homeDir = ".claude";
        instructionsFile = "CLAUDE.md";
        share = {
          enable = true;
          exclude = [
            ".claude.json"
            ".claude.json.tmp"
            ".claude.json.*"
            ".credentials.json"
          ];
          discard = [ "settings.json" ];
          backupKeep = 5;
        };
        mcp = {
          format = "claude";
          key = "mcpServers";
          files = [
            "settings.json"
            ".claude.json"
          ];
          exclusive = false;
        };
        files = {
          "settings.json".settings = {
            theme = "dark";
            env.DISABLE_TELEMETRY = agentsLib.migrate {
              from = "1";
              to = "";
            };
            defaultMode = agentsLib.delete;
            permissions = {
              allow = agentsLib.union [ "Bash(git status)" ];
              deny = agentsLib.without [ "WebSearch" ];
            };
            statusLine = agentsLib.force {
              type = "command";
              command = "echo status";
            };
          };
          ".claude.json" = {
            scope = "instances";
            extraTargets = [ ".claude.json" ];
          };
          "policy.json" = {
            strategy = "link";
            source = pkgs.writeText "claude-policy.json" "{\"managed\":true}\n";
          };
        };
      };
      codex = {
        executable = "${pkgs.hello}/bin/hello";
        envVar = "CODEX_HOME";
        homeDir = ".codex";
        share = {
          enable = true;
          exclude = [ "auth.json" ];
          history.sortKey = ".ts";
        };
        mcp = {
          format = "codex";
          key = "mcp_servers";
          files = [ "config.toml" ];
        };
        files."config.toml" = {
          onConflict = "overwrite";
          settings = {
            approval_policy = "never";
            features = agentsLib.force { goals = true; };
          };
        };
      };
      cursor-agent = {
        executable = "${pkgs.hello}/bin/hello";
        envVar = "CURSOR_HOME";
        mcp = {
          format = "cursor";
          key = "mcpServers";
          files = [ "mcp.json" ];
        };
        files."mcp.json" = {
          scope = "instances";
          strategy = "overwrite";
        };
      };
      opencode = {
        executable = "${pkgs.hello}/bin/hello";
        envVar = "OPENCODE_CONFIG_DIR";
        homeDir = ".config/opencode";
        mcp = {
          format = "opencode";
          key = "mcp";
          files = [ "opencode.json" ];
        };
        files."opencode.json".settings =
          { dir }:
          {
            data.directory = dir;
          };
      };
      devin = {
        executable = "${pkgs.hello}/bin/hello";
        envVar = "DEVIN_HOME";
        homeDir = ".config/devin";
        mcp = {
          format = "devin";
          key = "mcpServers";
          files = [ "mcp_config.json" ];
        };
        files."mcp_config.json" = { };
      };
      agy = {
        executable = "${pkgs.hello}/bin/hello";
        envVar = "GEMINI_HOME";
        homeDir = ".gemini";
        mcp = {
          format = "agy";
          key = "mcpServers";
          files = [ "config/mcp_config.json" ];
        };
        files."config/mcp_config.json" = {
          strategy = "overwrite";
        };
      };
    };

    instances = {
      "claude.personal" = {
        env.EDITOR = "nano";
        extraArgs = [
          "--profile"
          "personal work"
        ];
      };
      "claude.work" = { };
      "claude-worker" = {
        type = "claude";
        dir = ".agents/.claude-worker";
        share = false;
        wrapper.enable = false;
        instructions = pkgs.writeText "AGENTS-worker.md" "Instructions for unattended runs.\n";
        extraWrappers."claude.worker-run" = {
          executable = "${pkgs.hello}/bin/hello";
          makeWrapperArgs = [
            "--add-flags"
            "--unattended"
          ];
        };
      };
      "codex.personal".extraWrappers."codex.alt".makeWrapperArgs = [
        "--add-flags"
        "-p alt"
      ];
      "cursor-agent.personal" = { };
      "opencode.personal" = { };
      "devin.personal" = { };
      "agy.personal" = { };
    };

    aliases.cursor-agent = "cursor-agent.personal";

    mcpServers = {
      docs = {
        url = "https://example.com/mcp";
        headers."X-Client" = "nix-agents";
        enableFor = [
          "claude"
          "cursor-agent"
          "devin"
          "agy"
        ];
      };
      tracker = {
        url = "https://tracker.example.com/mcp";
        bearerTokenEnvVar = "TRACKER_API_KEY";
      };
      vault = {
        url = "https://vault.example.com/mcp";
        bearerTokenFile = "~/.config/vault/key";
      };
      filesystem = {
        command = "${pkgs.hello}/bin/hello";
        args = [ "--stdio" ];
        env.LOG_LEVEL = "info";
        enableFor = [
          "claude"
          "codex"
          "opencode"
        ];
      };
      local = {
        url = "http://127.0.0.1:3733/mcp";
        service = {
          description = "Local MCP server shared by every agent";
          execStart = "${pkgs.hello}/bin/hello";
          environment.LOG_LEVEL = "info";
        };
      };
    };

    zshFunctions.codex = "CODEX_WRAPPED=1 command codex.personal";
  };
}
