{
  pkgs,
  homeManager,
  module,
  home,
  homeManagerModules ? {
    agents = module;
    default = module;
  },
  readmePath ? ../README.md,
}:
let
  inherit (pkgs) lib;
  agentsLib = import ../lib.nix { inherit lib; };
  mcpLib = import ../mcp.nix { inherit lib pkgs; };

  probe = pkgs.writeShellScript "agent-probe" ''
    printf '%s\0' "$PROBE_CONFIG_DIR" "$PROFILE_LABEL" "$@"
  '';
  probePackage = pkgs.runCommand "agent-probe-package" { } ''
    mkdir -p "$out/bin"
    cp ${probe} "$out/bin/probe executable"
  '';
  probeType = {
    executable = "${probePackage}/bin/probe executable";
    envVar = "PROBE_CONFIG_DIR";
  };
  mcpProbeType =
    format:
    let
      fileName = if format == "codex" then "config.toml" else "mcp.json";
    in
    probeType
    // {
      mcp = {
        inherit format;
        key =
          if format == "codex" then
            "mcp_servers"
          else if format == "opencode" then
            "mcp"
          else
            "mcpServers";
        files = [ fileName ];
      };
      files.${fileName} = { };
    };

  hmExtendedLib = import "${homeManager}/modules/lib/stdlib-extended.nix" lib;
  hmBaseModules =
    (import "${homeManager}/modules/modules.nix" {
      inherit pkgs;
      check = true;
      minimal = true;
      lib = hmExtendedLib;
    })
    ++ [
      {
        options.programs.zsh.initContent = lib.mkOption {
          type = lib.types.anything;
          default = "";
        };
      }
    ];

  mkHomeWithModule =
    mod: cfg:
    homeManager.lib.homeManagerConfiguration {
      inherit pkgs;
      modules = [
        mod
        home
        cfg
      ];
    };

  mkHome =
    config:
    mkHomeWithModule module {
      programs.agents = {
        enable = true;
      }
      // config;
    };

  mkHomeUnchecked =
    config:
    hmExtendedLib.evalModules {
      class = "homeManager";
      specialArgs.modulesPath = "${homeManager}/modules";
      modules = [
        module
        home
        {
          programs.agents = {
            enable = true;
          }
          // config;
        }
      ]
      ++ hmBaseModules;
    };

  mkActivationScript =
    name: hmCfg:
    pkgs.writeShellScript name (
      "set -euo pipefail\n"
      + lib.concatMapStringsSep "\n" (step: hmCfg.config.home.activation.${step}.data) [
        "agentsDirs"
        "agentsCommon"
        "agentsShare"
        "agentsFiles"
      ]
    );

  dummySource = pkgs.writeText "dummy.json" "{}\n";

  cases = {
    unknownType = {
      config.instances."unknown.personal" = { };
      expected = "unknown type 'unknown'";
    };
    invalidInstance = {
      config = {
        types.probe = probeType;
        instances."probe..personal" = { };
      };
      expected = "invalid instance name";
    };
    duplicateExecutable = {
      config = {
        types.probe = probeType;
        instances."probe.personal".extraWrappers."probe.personal" = { };
        aliases."probe.personal" = "probe.other";
      };
      expected = "duplicate executable name 'probe.personal'";
    };
    invalidAlias = {
      config.aliases."invalid/name" = "/bin/false";
      expected = "invalid executable name 'invalid/name'";
    };
    selfAlias = {
      config.aliases."probe.self" = "probe.self";
      expected = "alias cannot target itself";
    };
    unsafePath = {
      config.baseDir = "../other";
      expected = "use a non-empty relative path";
    };
    overlappingDirs = {
      config = {
        types.probe = probeType;
        instances."probe.first".dir = "agents/first";
        instances."probe.second".dir = "agents/first/second";
      };
      expected = "overlaps with";
    };
    overlappingHomeDir = {
      config = {
        types.probe = probeType // {
          homeDir = ".probe/shared";
        };
        instances."probe.personal".dir = ".probe/shared/sub";
      };
      expected = "overlaps with";
    };
    invalidEnvName = {
      config = {
        types.probe = probeType;
        instances."probe.personal".env."NOT-NAME" = "invalid";
      };
      expected = "instances.probe.personal.env: keys must be valid";
    };
    envOverride = {
      config = {
        types.probe = probeType;
        instances."probe.personal".env.PROBE_CONFIG_DIR = "invalid";
      };
      expected = "instances.probe.personal.env: do not override";
    };
    wrapperArgsOverrideSet = {
      config = {
        types.probe = probeType;
        instances."probe.personal".wrapper.makeWrapperArgs = [
          "--set"
          "PROBE_CONFIG_DIR"
          "/tmp/evil"
        ];
      };
      expected = "wrapper.makeWrapperArgs: do not override";
    };
    extraWrapperArgsOverrideUnset = {
      config = {
        types.probe = probeType;
        instances."probe.personal".extraWrappers."probe.alt".makeWrapperArgs = [
          "--unset"
          "PROBE_CONFIG_DIR"
        ];
      };
      expected = "extraWrappers.probe.alt.makeWrapperArgs: do not override";
    };
    missingExecutable = {
      config = {
        types.probe = { inherit (probeType) envVar; };
        instances."probe.personal" = { };
      };
      expected = "types.probe.executable: must be set when package is null";
    };
    missingMcpFile = {
      config.types.probe = probeType // {
        mcp = {
          format = "codex";
          key = "mcp_servers";
          files = [ "missing.toml" ];
        };
      };
      expected = "mcp.files: 'missing.toml' is not declared";
    };
    sharedInstanceInstructions = {
      config = {
        types.probe = probeType // {
          share.enable = true;
        };
        instances."probe.personal".instructions = dummySource;
      };
      expected = "instructions of a shared instance come from programs.agents.instructions";
    };
    mcpNeitherUrlNorCommand = {
      config.mcpServers.empty = { };
      expected = "set exactly one of url and command";
    };
    mcpBothUrlAndCommand = {
      config.mcpServers.both = {
        url = "https://example.com/mcp";
        command = "/bin/true";
      };
      expected = "set exactly one of url and command";
    };
    mcpInvalidEnableFor = {
      config = {
        types.probe = probeType;
        mcpServers.docs = {
          url = "https://example.com/mcp";
          enableFor = [ "probe" ];
        };
      };
      expected = "enableFor: type 'probe' has no mcp output";
    };
    mcpLinkWithBearerTokenFile = {
      config = {
        types.probe = probeType // {
          mcp = {
            format = "cursor";
            key = "mcpServers";
            files = [ "mcp.json" ];
          };
          files."mcp.json".strategy = "link";
        };
        mcpServers.vault = {
          url = "https://example.com/mcp";
          bearerTokenFile = "~/.config/vault/key";
        };
      };
      expected = "bearerTokenFile cannot be resolved with strategy = \"link\"";
    };
    sourceWithMerge = {
      config.types.probe = probeType // {
        files."cfg.json" = {
          strategy = "merge";
          source = dummySource;
        };
      };
      expected = "source cannot be merged";
    };
    sourceWithSettings = {
      config.types.probe = probeType // {
        files."cfg.json" = {
          strategy = "overwrite";
          source = dummySource;
          settings.foo = "bar";
        };
      };
      expected = "source cannot be combined with settings";
    };
    sourceWithMcpFile = {
      config.types.probe = probeType // {
        mcp = {
          format = "cursor";
          key = "mcpServers";
          files = [ "mcp.json" ];
        };
        files."mcp.json" = {
          strategy = "overwrite";
          source = dummySource;
        };
      };
      expected = "source cannot be used for a file listed in mcp.files";
    };
    duplicateTargetExtraTargets = {
      config.types.probe = probeType // {
        files."cfg.json".extraTargets = [
          ".dup.json"
          ".dup.json"
        ];
      };
      expected = "duplicate target path '.dup.json'";
    };
    duplicateTargetInstructionsCollision = {
      config = {
        instructions = dummySource;
        types.probe = probeType // {
          share.enable = true;
          instructionsFile = "AGENTS.md";
          files."AGENTS.md".settings.a = 1;
        };
      };
      expected = "duplicate target path";
    };
    mcpBothBearerTokens = {
      config = {
        types.probe = mcpProbeType "cursor";
        mcpServers.vault = {
          url = "https://example.com/mcp";
          bearerTokenEnvVar = "VAULT_TOKEN";
          bearerTokenFile = "~/.config/vault/key";
        };
      };
      expected = "set at most one of bearerTokenEnvVar and bearerTokenFile";
    };
    mcpStdioWithHttpOpts = {
      config = {
        types.probe = mcpProbeType "cursor";
        mcpServers.local = {
          command = "/bin/true";
          headers."X-Test" = "1";
        };
      };
      expected = "require url (HTTP server), not command";
    };
    mcpHttpWithStdioOpts = {
      config = {
        types.probe = mcpProbeType "cursor";
        mcpServers.remote = {
          url = "https://example.com/mcp";
          args = [ "--bad" ];
        };
      };
      expected = "require command (stdio server), not url";
    };
    mcpInvalidEnvKey = {
      config = {
        types.probe = mcpProbeType "cursor";
        mcpServers.local = {
          command = "/bin/true";
          env."BAD-KEY" = "1";
        };
      };
      expected = "mcpServers.local.env: keys must be valid";
    };
    mcpInvalidServiceName = {
      config = {
        types.probe = mcpProbeType "cursor";
        mcpServers."bad/unit" = {
          url = "http://127.0.0.1:3999/mcp";
          service = {
            description = "bad service";
            execStart = "/bin/true";
          };
        };
      };
      expected = "valid systemd unit identifier when service is set";
    };
    invalidZshFunctionName = {
      config.zshFunctions."bad/fn" = "echo hi";
      expected = "zshFunctions.bad/fn: invalid function name";
    };
    invalidTypeName = {
      config.types."bad/type" = probeType;
      expected = "types.bad/type: invalid type name";
    };
  };

  typeErrorCases = {
    invalidTypeEnv = {
      types.probe = probeType // {
        envVar = "NO-HYPHENS";
      };
      instances."probe.personal" = { };
    };
    invalidBearerTokenEnvVar = {
      types.probe = mcpProbeType "cursor";
      mcpServers.bad = {
        url = "https://example.com/mcp";
        bearerTokenEnvVar = "123-BAD";
      };
    };
    emptyBearerTokenFile = {
      types.probe = mcpProbeType "cursor";
      mcpServers.bad = {
        url = "https://example.com/mcp";
        bearerTokenFile = "";
      };
    };
    emptyMcpKey = {
      types.probe = probeType // {
        mcp = {
          format = "cursor";
          key = "";
          files = [ "mcp.json" ];
        };
        files."mcp.json" = { };
      };
    };
    emptyAliasTarget = {
      aliases.bad = "";
    };
    emptyTypeExecutable = {
      types.probe = {
        executable = "";
        envVar = "PROBE_CONFIG_DIR";
      };
    };
  };

  checkedAssertionCases =
    assert
      !(builtins.tryEval (mkHome cases.unknownType.config).activationPackage.drvPath).success
      || throw "Expected homeManagerConfiguration to abort on failed assertions";
    lib.mapAttrsToList (
      name: case:
      let
        hmUnchecked = mkHomeUnchecked case.config;
        failed = map (a: a.message) (lib.filter (a: !a.assertion) hmUnchecked.config.assertions);
        matched = lib.any (msg: lib.hasInfix case.expected msg) failed;
      in
      if failed == [ ] then
        throw "Expected nix-agents assertion failure for ${name} containing '${case.expected}', but all assertions passed"
      else if !matched then
        throw "Expected nix-agents assertion for ${name} to contain '${case.expected}', got: ${lib.concatStringsSep "; " failed}"
      else
        "assertion:${name}"
    ) cases;

  checkedTypeErrorCases = lib.mapAttrsToList (
    name: cfg:
    let
      evalOk =
        (builtins.tryEval (
          builtins.deepSeq (map (a: a.assertion) (mkHomeUnchecked cfg).config.assertions) true
        )).success;
    in
    if !evalOk then "type:${name}" else throw "Expected nix-agents option type check to reject ${name}"
  ) typeErrorCases;

  moduleInterfaceChecks =
    let
      readmeText = builtins.readFile readmePath;
      sampleMod =
        { agentsLib, ... }:
        {
          programs.agents = {
            enable = true;
            types.probe = probeType // {
              files."s.json".settings.k = agentsLib.force "v";
            };
            instances."probe.personal" = { };
          };
        };
      agentsAliasHm = mkHomeWithModule homeManagerModules.agents sampleMod;
      defaultHm = mkHomeWithModule homeManagerModules.default sampleMod;
      requiredSnippets = [
        "nix-agents.homeManagerModules.default"
        "inputs.nix-agents.homeManagerModules.default"
        "home-manager.lib.homeManagerConfiguration"
      ];
      missingSnippets = lib.filter (s: !(lib.hasInfix s readmeText)) requiredSnippets;
    in
    if homeManagerModules.agents != homeManagerModules.default then
      throw "Expected homeManagerModules.agents to equal homeManagerModules.default"
    else if agentsAliasHm.activationPackage.drvPath != defaultHm.activationPackage.drvPath then
      throw "Expected homeManagerModules.agents and default to build identical activation packages"
    else if missingSnippets != [ ] then
      throw "README.md is missing installation snippets: ${lib.concatStringsSep ", " missingSnippets}"
    else
      [ "interface:homeManagerModules-and-readme" ];

  mcpRenderCheck =
    let
      tr = lib.getExe' pkgs.coreutils "tr";
      jq = lib.getExe pkgs.jq;
      expectedClaudeHelper = "file=\"\${HOME:?HOME must be set}\"/'dir with spaces/key' && [ -r \"$file\" ] && [ ! -d \"$file\" ] && token=$(${tr} -d ' \\t\\r\\n' < \"$file\") && [ -n \"$token\" ] && ${jq} -nc --arg t \"$token\" '{Authorization: (\"Bearer \" + $t)}'";
      placeholder = "__NIX_AGENTS_BEARER_TOKEN_FILE__:~/dir with spaces/key__";
      allTypes = [
        "claude"
        "codex"
        "cursor"
        "opencode"
        "devin"
        "agy"
      ];
      servers = {
        httpEnv = {
          url = "https://env.example.com/mcp";
          command = null;
          args = [ ];
          env = { };
          headers."X-Team" = "core";
          bearerTokenEnvVar = "API_TOKEN";
          bearerTokenFile = null;
          enableFor = allTypes;
        };
        httpFile = {
          url = "https://file.example.com/mcp";
          command = null;
          args = [ ];
          env = { };
          headers = { };
          bearerTokenEnvVar = null;
          bearerTokenFile = "~/dir with spaces/key";
          enableFor = allTypes;
        };
        stdioFull = {
          url = null;
          command = "/usr/bin/mcp-stdio";
          args = [
            "--port"
            "0"
          ];
          env.LOG_LEVEL = "warn";
          headers = { };
          bearerTokenEnvVar = null;
          bearerTokenFile = null;
          enableFor = allTypes;
        };
        stdioBare = {
          url = null;
          command = "/usr/bin/mcp-bare";
          args = [ ];
          env = { };
          headers = { };
          bearerTokenEnvVar = null;
          bearerTokenFile = null;
          enableFor = [ "claude" ];
        };
      };
      expected = {
        claude = {
          httpEnv = {
            type = "http";
            url = "https://env.example.com/mcp";
            headers = {
              "X-Team" = "core";
              Authorization = "Bearer \${API_TOKEN}";
            };
          };
          httpFile = {
            type = "http";
            url = "https://file.example.com/mcp";
            headersHelper = expectedClaudeHelper;
          };
          stdioFull = {
            type = "stdio";
            command = "/usr/bin/mcp-stdio";
            args = [
              "--port"
              "0"
            ];
            env.LOG_LEVEL = "warn";
          };
          stdioBare = {
            type = "stdio";
            command = "/usr/bin/mcp-bare";
            args = [ ];
          };
        };
        codex = {
          httpEnv = {
            url = "https://env.example.com/mcp";
            bearer_token_env_var = "API_TOKEN";
            http_headers."X-Team" = "core";
          };
          httpFile = {
            url = "https://file.example.com/mcp";
            http_headers.Authorization = "Bearer ${placeholder}";
          };
          stdioFull = {
            command = "/usr/bin/mcp-stdio";
            args = [
              "--port"
              "0"
            ];
            env.LOG_LEVEL = "warn";
          };
        };
        cursor = {
          httpEnv = {
            url = "https://env.example.com/mcp";
            headers = {
              "X-Team" = "core";
              Authorization = "Bearer \${API_TOKEN}";
            };
          };
          httpFile = {
            url = "https://file.example.com/mcp";
            headers.Authorization = "Bearer ${placeholder}";
          };
          stdioFull = {
            type = "stdio";
            command = "/usr/bin/mcp-stdio";
            args = [
              "--port"
              "0"
            ];
            env.LOG_LEVEL = "warn";
          };
        };
        opencode = {
          httpEnv = {
            type = "remote";
            url = "https://env.example.com/mcp";
            oauth = false;
            headers = {
              "X-Team" = "core";
              Authorization = "Bearer {env:API_TOKEN}";
            };
          };
          httpFile = {
            type = "remote";
            url = "https://file.example.com/mcp";
            oauth = false;
            headers.Authorization = "Bearer ${placeholder}";
          };
          stdioFull = {
            type = "local";
            command = [
              "/usr/bin/mcp-stdio"
              "--port"
              "0"
            ];
            environment.LOG_LEVEL = "warn";
          };
        };
        devin = {
          httpEnv = {
            transport = "http";
            url = "https://env.example.com/mcp";
            headers = {
              "X-Team" = "core";
              Authorization = "Bearer \${API_TOKEN}";
            };
          };
          httpFile = {
            transport = "http";
            url = "https://file.example.com/mcp";
            headers.Authorization = "Bearer ${placeholder}";
          };
          stdioFull = {
            transport = "stdio";
            command = "/usr/bin/mcp-stdio";
            args = [
              "--port"
              "0"
            ];
            env.LOG_LEVEL = "warn";
          };
        };
        agy = {
          httpEnv = {
            disabled = false;
            serverUrl = "https://env.example.com/mcp";
            headers = {
              "X-Team" = "core";
              Authorization = "Bearer \${API_TOKEN}";
            };
          };
          httpFile = {
            disabled = false;
            serverUrl = "https://file.example.com/mcp";
            headers.Authorization = "Bearer ${placeholder}";
          };
          stdioFull = {
            disabled = false;
            command = "/usr/bin/mcp-stdio";
            args = [
              "--port"
              "0"
            ];
            env.LOG_LEVEL = "warn";
          };
        };
      };
      mismatches = lib.filter (
        fmt:
        mcpLib.render {
          format = fmt;
          typeName = fmt;
        } servers != expected.${fmt}
      ) allTypes;
    in
    if mismatches == [ ] then
      pkgs.writeText "agents-mcp-render" "ok\n"
    else
      let
        fmt = builtins.head mismatches;
        gotJson = builtins.toJSON (
          mcpLib.render {
            format = fmt;
            typeName = fmt;
          } servers
        );
        expJson = builtins.toJSON expected.${fmt};
      in
      throw "mcp-render mismatch for ${fmt}:\ngot: ${gotJson}\nexpected: ${expJson}";

  jsonOnlyHm = mkHome {
    types.probe = probeType // {
      homeDir = ".probe-json";
      files = {
        "warn.json".settings =
          { dir }:
          {
            targetDir = dir;
            plain = "declared";
            empty = { };
            nested.key = "v1";
            migrated = agentsLib.migrate {
              from = "old";
              to = "new";
            };
            removed = agentsLib.delete;
            forced = agentsLib.force { a = 1; };
          };
        "overwrite-conflict.json" = {
          onConflict = "overwrite";
          settings = {
            nested.key = "forced-by-overwrite";
            empty = { };
          };
        };
        "replace.json" = {
          strategy = "overwrite";
          settings = {
            empty = { };
            only = true;
          };
        };
      };
    };
    instances."probe.personal" = { };
  };
  jsonOnlyActivation = mkActivationScript "agents-json-only-activation" jsonOnlyHm;

  tomlHm = mkHome {
    types.codex = probeType // {
      homeDir = ".codex-test";
      files."config.toml" = {
        onConflict = "warn";
        settings = {
          approval_policy = "on-request";
          sandbox = agentsLib.force {
            network = false;
          };
        };
      };
    };
  };
  tomlActivation = mkActivationScript "agents-toml-activation" tomlHm;

  mergeAndFormatsCheck =
    pkgs.runCommand "agents-merge-and-formats"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.findutils
          pkgs.jq
          pkgs.yq-go
        ];
        exportReferencesGraph = [
          "jsonClosure"
          jsonOnlyHm.activationPackage
        ];
      }
      ''
        set -euo pipefail

        if grep -E 'remarshal|yq-go' jsonClosure >/dev/null; then
          echo "Unexpected TOML dependency in JSON-only activationPackage closure" >&2
          grep -E 'remarshal|yq-go' jsonClosure >&2
          exit 1
        fi

        export HOME="$TMPDIR/merge-home"
        mkdir -p "$HOME/.probe-json"

        printf '\n  \n' > "$HOME/.probe-json/warn.json"
        ${jsonOnlyActivation}
        jq -e '
          .plain == "declared"
          and .empty == {}
          and .nested.key == "v1"
          and .forced == {"a": 1}
          and (.targetDir | endswith("/.probe-json"))
          and (has("removed") | not)
        ' "$HOME/.probe-json/warn.json"

        touch -d '2021-02-03T04:05:06Z' "$HOME/.probe-json/warn.json"
        ino_before=$(stat -c '%i' "$HOME/.probe-json/warn.json")
        mtime_before=$(stat -c '%Y' "$HOME/.probe-json/warn.json")
        ${jsonOnlyActivation}
        test "$(stat -c '%i' "$HOME/.probe-json/warn.json")" = "$ino_before"
        test "$(stat -c '%Y' "$HOME/.probe-json/warn.json")" = "$mtime_before"

        cat > "$HOME/.probe-json/warn.json" <<'EOF'
        {"plain":"user-custom","nested":"scalar-parent","migrated":"old","removed":"drop-me","extra":"kept"}
        EOF
        chmod 0600 "$HOME/.probe-json/warn.json"
        cat > "$HOME/.probe-json/overwrite-conflict.json" <<'EOF'
        {"nested":"scalar-parent","keep":42}
        EOF
        chmod 0600 "$HOME/.probe-json/overwrite-conflict.json"
        printf '{"stale":1}\n' > "$HOME/.probe-json/replace.json"
        chmod 0600 "$HOME/.probe-json/replace.json"

        ${jsonOnlyActivation}

        test "$(stat -c '%a' "$HOME/.probe-json/warn.json")" = 600
        test "$(stat -c '%a' "$HOME/.probe-json/overwrite-conflict.json")" = 600
        test "$(stat -c '%a' "$HOME/.probe-json/replace.json")" = 600

        jq -e '
          .plain == "user-custom"
          and .nested == "scalar-parent"
          and .migrated == "new"
          and .extra == "kept"
          and (has("removed") | not)
        ' "$HOME/.probe-json/warn.json"
        grep -F '.plain:' "$HOME/.agents/settings-warnings.log" >/dev/null
        grep -F 'parent .nested is "scalar-parent"' "$HOME/.agents/settings-warnings.log" >/dev/null

        jq -e '.nested == {"key": "forced-by-overwrite"} and .empty == {} and .keep == 42' \
          "$HOME/.probe-json/overwrite-conflict.json"
        jq -e '. == {"empty": {}, "only": true}' "$HOME/.probe-json/replace.json"

        rm -f "$HOME/.probe-json/replace.json"
        ln -s ${dummySource} "$HOME/.probe-json/replace.json"
        ${jsonOnlyActivation}
        test -f "$HOME/.probe-json/replace.json"
        test ! -L "$HOME/.probe-json/replace.json"
        test "$(stat -c '%a' "$HOME/.probe-json/replace.json")" = 644

        printf '{broken json' > "$HOME/.probe-json/warn.json"
        if ${jsonOnlyActivation} 2>err.log; then
          echo "Expected malformed JSON to fail" >&2
          exit 1
        fi
        grep -F "$HOME/.probe-json/warn.json" err.log >/dev/null
        test -z "$(find "$HOME/.probe-json" -name '.agents-merge.*' -o -name '.agents-overwrite.*')"

        printf '[1, 2, 3]\n' > "$HOME/.probe-json/warn.json"
        if ${jsonOnlyActivation} 2>err2.log; then
          echo "Expected top-level JSON array to fail" >&2
          exit 1
        fi
        grep -F "$HOME/.probe-json/warn.json" err2.log >/dev/null

        mkdir -p "$HOME/.codex-test"
        printf '# leading comment only\n' > "$HOME/.codex-test/config.toml"
        ${tomlActivation}
        yq -p toml -o json "$HOME/.codex-test/config.toml" \
          | jq -e '.approval_policy == "on-request" and .sandbox.network == false'

        {
          printf 'custom_key = "preserved"\n'
          cat "$HOME/.codex-test/config.toml"
        } > "$HOME/.codex-test/config.toml.next"
        mv "$HOME/.codex-test/config.toml.next" "$HOME/.codex-test/config.toml"
        ${tomlActivation}
        yq -p toml -o json "$HOME/.codex-test/config.toml" \
          | jq -e '.custom_key == "preserved" and .approval_policy == "on-request"'

        printf 'broken = [1,\n' > "$HOME/.codex-test/config.toml"
        if ${tomlActivation} 2>toml-err.log; then
          echo "Expected malformed TOML to fail" >&2
          exit 1
        fi
        grep -F "$HOME/.codex-test/config.toml" toml-err.log >/dev/null
        test -z "$(find "$HOME/.codex-test" -name '.agents-merge.*')"

        touch "$out"
      '';

  specialSourceDir = pkgs.runCommand "special-source-dir" { } ''
    mkdir -p "$out"
    printf '{"fromSpecialSource":true}\n' > "$out/source's \$literal file.json"
  '';
  mcpTokensHm = mkHome {
    types = {
      claude = probeType // {
        homeDir = ".claude";
        mcp = {
          format = "claude";
          key = "mcpServers";
          files = [ "settings.json" ];
        };
        files."settings.json" = { };
      };
      cursor = probeType // {
        homeDir = ".cursor";
        mcp = {
          format = "cursor";
          key = "mcpServers";
          files = [ "mcp.json" ];
        };
        files = {
          "mcp.json" = { };
          "special.json" = {
            strategy = "overwrite";
            source = "${specialSourceDir}/source's $literal file.json";
          };
        };
      };
      stdioOnly = probeType // {
        homeDir = ".stdio-only";
        mcp = {
          format = "devin";
          key = "mcpServers";
          files = [ "mcp_config.json" ];
        };
        files."mcp_config.json" = { };
      };
    };
    mcpServers = {
      dunder = {
        url = "https://dunder.example.com/mcp";
        bearerTokenFile = "~/tok__dir/space key__1";
        headers."X-Keep" = "yes";
        enableFor = [
          "claude"
          "cursor"
        ];
      };
      missing = {
        url = "https://missing.example.com/mcp";
        bearerTokenFile = "~/tok__dir/missing_key";
        enableFor = [ "cursor" ];
      };
      emptyTok = {
        url = "https://empty.example.com/mcp";
        bearerTokenFile = "~/tok__dir/empty_key";
        enableFor = [ "cursor" ];
      };
      localStdio = {
        command = "${pkgs.coreutils}/bin/true";
        args = [ "--ok" ];
        env.STDIO_ENV = "1";
        enableFor = [
          "claude"
          "cursor"
          "stdioOnly"
        ];
      };
    };
  };
  mcpTokensActivation = mkActivationScript "agents-mcp-tokens-activation" mcpTokensHm;

  mcpAndTokensCheck =
    pkgs.runCommand "agents-mcp-and-tokens"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.jq
        ];
      }
      ''
        set -euo pipefail
        export HOME="$TMPDIR/home with spaces"
        mkdir -p "$HOME/tok__dir" "$HOME/.cursor"

        printf 'TOP_SECRET_UNLISTED_ORACLE' > "$HOME/unlisted_secret"
        jq -nc --arg p "Bearer __NIX_AGENTS_BEARER_TOKEN_FILE__:$HOME/unlisted_secret__" \
          '{unlistedProbe: $p}' > "$HOME/.cursor/mcp.json"

        secretVal='sec"ret\val$literal__ok'
        printf '  %s \r\n\t' "$secretVal" > "$HOME/tok__dir/space key__1"
        printf '  \t\r\n' > "$HOME/tok__dir/empty_key"

        ${mcpTokensActivation} 2>token-warn.log

        test "$(stat -c '%a' "$HOME/.cursor/mcp.json")" = 600
        test "$(stat -c '%a' "$HOME/.claude/settings.json")" = 644
        test "$(stat -c '%a' "$HOME/.stdio-only/mcp_config.json")" = 644

        if grep -F 'TOP_SECRET_UNLISTED_ORACLE' "$HOME/.cursor/mcp.json" >/dev/null; then
          echo "Unlisted bearerTokenFile placeholder was resolved!" >&2
          exit 1
        fi
        jq -e --arg exp "Bearer $secretVal" '
          .mcpServers.dunder.headers.Authorization == $exp
          and .mcpServers.dunder.headers["X-Keep"] == "yes"
          and (.mcpServers.missing | has("headers") | not)
          and (.mcpServers.emptyTok | has("headers") | not)
        ' "$HOME/.cursor/mcp.json"
        if jq '.mcpServers' "$HOME/.cursor/mcp.json" | grep -F '__NIX_AGENTS_BEARER_TOKEN_FILE__' >/dev/null; then
          echo "Unresolved placeholder remained in mcpServers output" >&2
          exit 1
        fi
        grep -F 'missing_key is not readable' token-warn.log >/dev/null
        grep -F 'empty_key is empty' token-warn.log >/dev/null

        jq -e '.fromSpecialSource == true' "$HOME/.cursor/special.json"

        helper=$(jq -r '.mcpServers.dunder.headersHelper' "$HOME/.claude/settings.json")
        helper_out=$(sh -c "$helper")
        printf '%s' "$helper_out" | jq -e --arg exp "Bearer $secretVal" '.Authorization == $exp'

        printf ' \n\t ' > "$HOME/tok__dir/space key__1"
        if bad_out=$(sh -c "$helper" 2>/dev/null); then
          echo "Expected headersHelper to fail on empty token file, got: $bad_out" >&2
          exit 1
        fi
        rm -f "$HOME/tok__dir/space key__1"
        if bad_out=$(sh -c "$helper" 2>/dev/null); then
          echo "Expected headersHelper to fail on missing token file, got: $bad_out" >&2
          exit 1
        fi

        merge_json=$(grep -o '/nix/store/[^ ]*-agents-merge-json' ${mcpTokensActivation} | head -n1)
        resolve_script=$(grep -o '/nix/store/[^ ]*-agents-resolve-tokens' "$merge_json" | head -n1)
        grep -F -- '--rawfile' "$resolve_script" >/dev/null
        if grep -E -- '--arg [^ ]+ "\$tok' "$resolve_script" >/dev/null; then
          echo "Resolver script passes token via --arg" >&2
          exit 1
        fi

        if [ -d /proc ]; then
          fifo="$TMPDIR/token.fifo"
          mkfifo "$fifo"
          canary="CANARY_ARGV_SECRET_TOKEN_98765"
          jq -nc --arg p "$fifo" --arg m "__NIX_AGENTS_BEARER_TOKEN_FILE__:''${fifo}__" \
            '[{path: $p, placeholder: $m}]' > "$TMPDIR/fifo-map.json"
          jq -nc --arg v "Bearer __NIX_AGENTS_BEARER_TOKEN_FILE__:''${fifo}__" \
            '{Authorization: $v}' > "$TMPDIR/fifo-in.json"

          "$resolve_script" "$TMPDIR/fifo-map.json" < "$TMPDIR/fifo-in.json" > "$TMPDIR/fifo-out.json" &
          res_pid=$!
          {
            printf '%s' "$canary"
            sleep 0.2
          } > "$fifo" &
          writer_pid=$!
          sleep 0.08
          for pdir in /proc/[0-9]*; do
            pid=''${pdir#/proc/}
            [ -r "$pdir/status" ] && [ -r "$pdir/cmdline" ] || continue
            ppid=$(grep -E '^PPid:' "$pdir/status" 2>/dev/null | tr -dc '0-9' || true)
            if [ "$pid" = "$res_pid" ] || [ "$ppid" = "$res_pid" ]; then
              if tr '\0' ' ' < "$pdir/cmdline" 2>/dev/null | grep -F "$canary" >/dev/null; then
                echo "Token canary leaked into process argv (pid=$pid)!" >&2
                kill "$writer_pid" "$res_pid" 2>/dev/null || true
                exit 1
              fi
            fi
          done
          wait "$writer_pid"
          wait "$res_pid"
          jq -e --arg exp "Bearer $canary" '.Authorization == $exp' "$TMPDIR/fifo-out.json"
        fi

        touch "$out"
      '';

  shareHmPhase1 = mkHome {
    types.probe = probeType // {
      share = {
        enable = true;
        dir = ".agents/.probe";
        exclude = [ "only-local.txt" ];
        forceLinks = [ "config/extra.json" ];
        discard = [ "drop-me.txt" ];
        keepFirst = [ "*.sqlite" ];
      };
      files = {
        "config/mcp_config.json" = {
          scope = "config";
          strategy = "overwrite";
          settings.sharedMcp = true;
        };
        "inst-state.json" = {
          scope = "instances";
          settings.perInstance = true;
        };
      };
    };
    instances = {
      "probe.one".dir = "teamA/leaf";
      "probe.two".dir = "teamB/leaf";
    };
  };
  shareActPhase1 = mkActivationScript "agents-share-phase1" shareHmPhase1;

  shareHmPhase2 = mkHome {
    types.probe = probeType // {
      share = {
        enable = true;
        dir = ".agents/.probe";
        exclude = [
          "only-local.txt"
          "secret-cred.json"
          "rel-secret.json"
          "private-dir"
        ];
        forceLinks = [ "config/extra.json" ];
        discard = [ "drop-me.txt" ];
        keepFirst = [ "*.sqlite" ];
      };
      files = {
        "config/mcp_config.json" = {
          scope = "config";
          strategy = "overwrite";
          settings.sharedMcp = true;
        };
        "inst-state.json" = {
          scope = "instances";
          settings.perInstance = true;
        };
      };
    };
    instances = {
      "probe.one".dir = "teamA/leaf";
      "probe.two".dir = "teamB/leaf";
    };
  };
  shareActPhase2 = mkActivationScript "agents-share-phase2" shareHmPhase2;

  shareReconcileCheck =
    pkgs.runCommand "agents-share-reconcile"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.findutils
          pkgs.jq
        ];
      }
      ''
        set -euo pipefail
        export HOME="$TMPDIR/share-home"
        p1="$HOME/teamA/leaf"
        p2="$HOME/teamB/leaf"
        shared="$HOME/.agents/.probe"
        mkdir -p "$p1" "$p2" "$shared" "$HOME/outside"

        printf 'external-body' > "$HOME/outside/note.md"
        ln -s "$HOME/outside/note.md" "$p1/ext-note.md"
        ln -s "$HOME/outside/dangling.md" "$p1/ext-dangling.md"

        mkdir -p "$shared/config"
        ln -s "$shared/config" "$p2/config"

        printf '{"timestamp":20,"msg":"shared-init"}' > "$shared/history.jsonl"
        printf '{"timestamp":30,"msg":"from-p1"}\nNOT_JSON{{{\n[1,2,3]\n{"timestamp":10,"msg":"earliest"}\n' > "$p1/history.jsonl"
        printf '{"timestamp":20,"msg":"shared-init"}\n{"timestamp":40,"msg":"from-p2"}\n' > "$p2/history.jsonl"

        mkdir -p "$p1/sessions" "$p2/sessions"
        printf 'p1-session' > "$p1/sessions/same.txt"
        printf 'p1-unique' > "$p1/sessions/p1.txt"
        printf 'p2-session' > "$p2/sessions/same.txt"
        printf 'p2-unique' > "$p2/sessions/p2.txt"

        printf 'first-db' > "$p1/cache.sqlite"
        printf 'second-db' > "$p2/cache.sqlite"
        printf 'trash' > "$p1/drop-me.txt"

        printf 'older' > "$p1/notes.txt"
        touch -d '2022-01-01T00:00:00Z' "$p1/notes.txt"
        printf 'newer' > "$p2/notes.txt"
        touch -d '2024-01-01T00:00:00Z' "$p2/notes.txt"

        printf '{"token":"secret"}' > "$p1/secret-cred.json"
        chmod 0600 "$p1/secret-cred.json"
        printf '{"rel":true}' > "$p1/rel-secret.json"
        chmod 0600 "$p1/rel-secret.json"
        mkdir -p "$p1/private-dir/sub"
        printf 'priv-nested' > "$p1/private-dir/sub/data.txt"
        chmod 0600 "$p1/private-dir/sub/data.txt"
        chmod 0700 "$p1/private-dir/sub" "$p1/private-dir"

        ${shareActPhase1}

        test "$(stat -c '%a' "$shared/history.jsonl")" = 600
        jq -sce 'map(.msg) == ["earliest", "shared-init", "from-p1", "from-p2"]' "$shared/history.jsonl" >/dev/null

        broot=$(find "$HOME/.agents" -maxdepth 1 -type d -name '.probe.backup-*' | head -n1)
        test -n "$broot"
        test "$(stat -c '%a' "$broot")" = 700
        test -f "$broot/_shared/history.jsonl"
        test -f "$broot/teamA__leaf/notes.txt"
        test -f "$broot/teamB__leaf/notes.txt"
        test "$(cat "$broot/teamB__leaf/sessions/same.txt")" = p2-session
        test "$(cat "$shared/sessions/same.txt")" = p1-session
        test "$(cat "$shared/sessions/p1.txt")" = p1-unique
        test "$(cat "$shared/sessions/p2.txt")" = p2-unique

        test "$(cat "$shared/cache.sqlite")" = first-db
        test ! -e "$shared/drop-me.txt"
        test ! -L "$p1/drop-me.txt"
        test "$(cat "$shared/notes.txt")" = newer

        test "$(readlink "$p1/ext-note.md")" = "$HOME/outside/note.md"
        test "$(readlink "$p1/ext-dangling.md")" = "$HOME/outside/dangling.md"

        test -f "$p1/inst-state.json"
        test ! -L "$p1/inst-state.json"
        test -f "$p2/inst-state.json"
        test ! -L "$p2/inst-state.json"
        test ! -e "$shared/inst-state.json"

        test ! -L "$shared/config/extra.json"
        jq -e '.sharedMcp == true' "$p1/config/mcp_config.json" >/dev/null
        jq -e '.sharedMcp == true' "$p2/config/mcp_config.json" >/dev/null

        bcount=$(find "$HOME/.agents" -maxdepth 1 -type d -name '.probe.backup-*' | wc -l)
        ${shareActPhase1}
        ${shareActPhase1}
        test "$(find "$HOME/.agents" -maxdepth 1 -type d -name '.probe.backup-*' | wc -l)" = "$bcount"

        rm -f "$p1/rel-secret.json"
        ln -s "../../.agents/.probe/rel-secret.json" "$p1/rel-secret.json"

        ${shareActPhase2}

        for inst in "$p1" "$p2"; do
          test -f "$inst/secret-cred.json"
          test ! -L "$inst/secret-cred.json"
          test "$(stat -c '%a' "$inst/secret-cred.json")" = 600
          jq -e '.token == "secret"' "$inst/secret-cred.json" >/dev/null

          test -f "$inst/rel-secret.json"
          test ! -L "$inst/rel-secret.json"
          test "$(stat -c '%a' "$inst/rel-secret.json")" = 600

          test -d "$inst/private-dir"
          test ! -L "$inst/private-dir"
          test "$(stat -c '%a' "$inst/private-dir")" = 700
          test "$(stat -c '%a' "$inst/private-dir/sub/data.txt")" = 600
          test "$(cat "$inst/private-dir/sub/data.txt")" = priv-nested
        done

        touch "$out"
      '';

  instanceDir = "agent state/profile's $literal";
  otherDir = "agent state/other profile";
  sharedDir = "agent state/shared's $literal";
  prefs = "prefs's $literal.json";
  commonFile = "nested directory/common's $literal.txt";
  label = "a profile's \"quoted\" label with $literal *";
  literalArg = "two words * with 'quotes' and $literal";
  hm = mkHome {
    types = {
      probe = probeType // {
        share = {
          enable = true;
          dir = sharedDir;
          exclude = [ "auth *.json" ];
          forceLinks = [ "auth synthetic.json" ];
        };
        files.${prefs}.settings = {
          activated = true;
        };
      };
      ext = {
        executable = "custom-host-agent";
        envVar = "EXT_AGENT_HOME";
      };
    };
    common.ensureFiles = [ commonFile ];
    common.directories = [ "scratch space" ];
    instances = {
      "probe.personal" = {
        dir = instanceDir;
        env.PROFILE_LABEL = label;
        extraArgs = [
          "--note"
          literalArg
          ""
        ];
        extraWrappers."probe.alternate".makeWrapperArgs = [
          "--add-flags"
          "--alternate"
        ];
      };
      "probe.other" = {
        dir = otherDir;
        share = false;
        env.PROFILE_LABEL = "other";
      };
      "probe.disabled" = {
        wrapper.enable = false;
        share = false;
      };
      "ext.personal" = {
        env.EXT_TAG = "host-wrapped";
        extraArgs = [ "--from-wrapper" ];
      };
    };
    aliases."probe.alias" = "probe.personal";
    aliases."probe.disabled" = "probe.other";
    mcpServers.daemon = {
      url = "http://127.0.0.1:3888/mcp";
      enableFor = [ ];
      service = {
        description = "Test MCP daemon";
        execStart = "${pkgs.coreutils}/bin/true";
      };
    };
  };
  systemdCheck =
    if pkgs.stdenv.hostPlatform.isLinux then
      let
        svc = hm.config.systemd.user.services."daemon-mcp".Service;
      in
      svc.Restart == "on-failure" && svc.RestartSec == "2s"
    else
      true;
  wrapperNames = [
    "probe.personal"
    "probe.alternate"
    "probe.other"
    "probe.alias"
    "probe.disabled"
    "ext.personal"
  ];
  wrappers = lib.filter (drv: builtins.elem (lib.getName drv) wrapperNames) hm.config.home.packages;
  activation = mkActivationScript "agents-test-activation" hm;

  pbtHm = mkHome {
    types = {
      jprobe = probeType // {
        share.enable = true;
        mcp = {
          format = "cursor";
          key = "mcpServers";
          files = [ "mcp.json" ];
        };
        files."mcp.json" = { };
      };
      tprobe = probeType // {
        homeDir = ".tprobe";
        files."config.toml".settings.ok = true;
      };
    };
    instances."jprobe.one" = { };
    mcpServers.tok = {
      url = "https://example.com/mcp";
      bearerTokenFile = "~/.config/tok";
      enableFor = [ "jprobe" ];
    };
  };
  pbtActivation = mkActivationScript "agents-pbt-activation" pbtHm;

  pbtCheck =
    pkgs.runCommand "agents-pbt"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.python3
        ];
      }
      ''
        set -euo pipefail
        export AGENTS_MERGE_JSON
        export AGENTS_MERGE_TOML
        export AGENTS_RESOLVE_TOKENS
        export AGENTS_SHARE
        AGENTS_MERGE_JSON=$(grep -o '/nix/store/[^ ]*-agents-merge-json' ${pbtActivation} | head -n1)
        AGENTS_MERGE_TOML=$(grep -o '/nix/store/[^ ]*-agents-merge-toml' ${pbtActivation} | head -n1)
        AGENTS_RESOLVE_TOKENS=$(grep -o '/nix/store/[^ ]*-agents-resolve-tokens' "$AGENTS_MERGE_JSON" | head -n1)
        AGENTS_SHARE=$(grep -o '/nix/store/[^ ]*-agents-share/bin/agents-share' ${pbtActivation} | head -n1)

        test -x "$AGENTS_MERGE_JSON"
        test -x "$AGENTS_MERGE_TOML"
        test -x "$AGENTS_RESOLVE_TOKENS"
        test -x "$AGENTS_SHARE"

        python3 ${./pbt.py}
        touch "$out"
      '';
in
assert systemdCheck || throw "Expected systemd user service RestartSec = 2s";
{
  validation = pkgs.writeText "agents-validation-cases" (
    lib.concatStringsSep "\n" (checkedAssertionCases ++ checkedTypeErrorCases ++ moduleInterfaceChecks)
  );
  mcp-render = mcpRenderCheck;
  merge-and-formats = mergeAndFormatsCheck;
  mcp-and-tokens = mcpAndTokensCheck;
  share-reconcile = shareReconcileCheck;
  pbt = pbtCheck;
  wrappers-and-activation =
    pkgs.runCommand "agents-wrapper-and-activation"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.jq
        ];
      }
      ''
        set -euo pipefail
        export HOME="$TMPDIR/test home"
        mkdir -p "$TMPDIR/host-bin"
        cat > "$TMPDIR/host-bin/custom-host-agent" <<'EOF'
        #!/bin/sh
        printf '%s|%s|%s\n' "$EXT_AGENT_HOME" "$EXT_TAG" "$*"
        EOF
        chmod +x "$TMPDIR/host-bin/custom-host-agent"
        export PATH=${lib.makeBinPath wrappers}:"$TMPDIR/host-bin:$PATH"

        if HOME="" probe.personal >/dev/null 2>&1; then
          echo "Expected wrapper to fail when HOME is empty" >&2
          exit 1
        fi
        if (unset HOME; probe.personal) >/dev/null 2>&1; then
          echo "Expected wrapper to fail when HOME is unset" >&2
          exit 1
        fi

        ext_out=$(ext.personal --caller-arg)
        test "$ext_out" = "$HOME/.agents/.ext.personal|host-wrapped|--from-wrapper --caller-arg"

        personal="$HOME"/${lib.escapeShellArg instanceDir}
        other="$HOME"/${lib.escapeShellArg otherDir}
        shared="$HOME"/${lib.escapeShellArg sharedDir}
        prefs=${lib.escapeShellArg prefs}

        mkdir -p "$personal"
        printf '%s' private > "$personal/auth synthetic.json"

        ${activation}
        ${activation}
        test -d "$HOME/.agents/share/scratch space"
        test -f "$HOME/.agents/share"/${lib.escapeShellArg commonFile}
        test -L "$personal/$prefs"
        test ! -L "$personal/auth synthetic.json"
        test ! -e "$shared/auth synthetic.json"
        test ! -e "$other/$prefs"
        jq -e '.activated == true' "$personal/$prefs"
        test "$(cat "$personal/auth synthetic.json")" = private

        printf '%s\0' "$personal" ${
          lib.escapeShellArgs [
            label
            "--note"
            literalArg
            ""
          ]
        } 'user arg' > expected
        probe.personal 'user arg' > actual
        cmp expected actual
        probe.alias 'user arg' > actual
        cmp expected actual

        printf '%s\0' "$personal" ${
          lib.escapeShellArgs [
            label
            "--note"
            literalArg
            ""
          ]
        } '--alternate' 'user arg' > expected
        probe.alternate 'user arg' > actual
        cmp expected actual

        printf '%s\0' "$other" other 'user arg' > expected
        probe.other 'user arg' > actual
        cmp expected actual
        probe.disabled 'user arg' > actual
        cmp expected actual

        mkdir -p "$personal/collision"
        printf '%s' local > "$personal/collision/note.txt"
        printf '%s' shared > "$shared/collision"
        if ${activation} > collision.log 2>&1; then
          echo "Expected activation to reject the file/directory collision" >&2
          exit 1
        fi
        test "$(cat "$personal/collision/note.txt")" = local
        test "$(cat "$shared/collision")" = shared

        touch "$out"
      '';
}
