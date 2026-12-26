{
  pkgs,
  homeManager,
  module,
  home,
  homeManagerModules ? {
    agents = module;
    default = module;
  },
  homeModules ? homeManagerModules,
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
    hmPkgs:
    (import "${homeManager}/modules/modules.nix" {
      pkgs = hmPkgs;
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

  mkHomeUnchecked = mkHomeUncheckedWithPkgs pkgs;

  mkHomeUncheckedWithPkgs =
    hmPkgs: config:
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
      ++ hmBaseModules hmPkgs;
    };

  mkActivationScript =
    name: hmCfg:
    pkgs.writeShellScript name (
      "set -euo pipefail\n"
      + lib.concatMapStringsSep "\n" (step: hmCfg.config.home.activation.${step}.data) [
        "agentsInstructions"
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
    warningsFileOverManagedFile = {
      config = {
        warningsFile = ".probe/settings.json";
        types.probe = probeType // {
          homeDir = ".probe";
          files."settings.json".settings.a = 1;
        };
      };
      expected = "warningsFile: '.probe/settings.json' is also used by types.probe.files.settings.json (.probe)";
    };
    warningsFileOverExtraTarget = {
      config = {
        warningsFile = ".extra.json";
        types.probe = probeType // {
          files."cfg.json".extraTargets = [ ".extra.json" ];
        };
      };
      expected = "warningsFile: '.extra.json' is also used by types.probe.files.cfg.json.extraTargets[0]";
    };
    warningsFileOverEnsuredFile = {
      config = {
        warningsFile = ".agents/common/notes.md";
        common.dir = ".agents/common";
        common.ensureFiles = [ "notes.md" ];
      };
      expected = "warningsFile: '.agents/common/notes.md' is also used by common.ensureFiles";
    };
    warningsFileOverLinkedHistory = {
      config = {
        warningsFile = "team/one/history.jsonl";
        types.probe = probeType // {
          share.enable = true;
        };
        instances."probe.one".dir = "team/one";
      };
      expected = "warningsFile: 'team/one/history.jsonl' is also used by types.probe (team/one)";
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
    mcpAuthorizationHeaderWithToken = {
      config = {
        types.probe = mcpProbeType "cursor";
        mcpServers.vault = {
          url = "https://example.com/mcp";
          headers.authorization = "Bearer literal";
          bearerTokenEnvVar = "VAULT_TOKEN";
        };
      };
      expected = "headers.Authorization cannot be combined with bearerTokenEnvVar or bearerTokenFile";
    };
    mcpKeyInSettings = {
      config.types.probe = mcpProbeType "cursor" // {
        homeDir = ".probe";
        files."mcp.json".settings.mcpServers.manual.url = "https://example.com/mcp";
      };
      expected = "do not set the mcp.key 'mcpServers'";
    };
    mcpKeyInFunctionSettings = {
      config.types.probe = mcpProbeType "cursor" // {
        homeDir = ".probe";
        files."mcp.json".settings =
          { dir }:
          {
            mcpServers.manual.cwd = dir;
          };
      };
      expected = "do not set the mcp.key 'mcpServers'";
    };
    mcpInvalidServiceEnvKey = {
      config = {
        types.probe = mcpProbeType "cursor";
        mcpServers.local = {
          url = "http://127.0.0.1:3999/mcp";
          service = {
            description = "bad environment";
            execStart = "/bin/true";
            environment."BAD-KEY" = "1";
          };
        };
      };
      expected = "service.environment: keys must be valid";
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
    zeroBackupKeep = {
      types.probe = probeType // {
        share = {
          enable = true;
          backupKeep = 0;
        };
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
          let
            hmCfg = (mkHomeUnchecked cfg).config;
          in
          builtins.deepSeq [
            (map (a: a.assertion) hmCfg.assertions)
            hmCfg.home.activation.agentsShare.data
          ] true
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
    else if (builtins.tryEval (agentsLib.union "not a list").items).success then
      throw "Expected agentsLib.union to reject a value that is not a list"
    else if homeModules != homeManagerModules then
      throw "Expected homeModules to equal homeManagerModules"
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
            allow = agentsLib.union [
              "a"
              "b"
              "a"
            ];
            deny = agentsLib.without [ "x" ];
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
            allow = agentsLib.union [
              "a"
              "a"
            ];
            deny = agentsLib.without [ "x" ];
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
          and .allow == ["a", "b"]
          and (has("migrated") | not)
          and (has("deny") | not)
          and .nested.key == "v1"
          and .forced == {"a": 1}
          and (.targetDir | endswith("/.probe-json"))
          and (has("removed") | not)
        ' "$HOME/.probe-json/warn.json"

        test ! -e "$HOME/.agents/settings-warnings.log"

        touch -d '2021-02-03T04:05:06Z' "$HOME/.probe-json/warn.json"
        ino_before=$(stat -c '%i' "$HOME/.probe-json/warn.json")
        mtime_before=$(stat -c '%Y' "$HOME/.probe-json/warn.json")
        ${jsonOnlyActivation}
        test "$(stat -c '%i' "$HOME/.probe-json/warn.json")" = "$ino_before"
        test "$(stat -c '%Y' "$HOME/.probe-json/warn.json")" = "$mtime_before"

        cat > "$HOME/.probe-json/warn.json" <<'EOF'
        {"plain":"user-custom","nested":"scalar-parent","migrated":"old","removed":"drop-me","extra":"kept","allow":["z","b"],"deny":["x","y","x"]}
        EOF
        chmod 0600 "$HOME/.probe-json/warn.json"
        cat > "$HOME/.probe-json/overwrite-conflict.json" <<'EOF'
        {"nested":"scalar-parent","keep":42}
        EOF
        chmod 0600 "$HOME/.probe-json/overwrite-conflict.json"
        printf '{"stale":1}\n' > "$HOME/.probe-json/replace.json"
        chmod 0600 "$HOME/.probe-json/replace.json"

        ${jsonOnlyActivation} 2>summary.log

        test "$(stat -c '%a' "$HOME/.probe-json/warn.json")" = 600
        test "$(stat -c '%a' "$HOME/.probe-json/overwrite-conflict.json")" = 600
        test "$(stat -c '%a' "$HOME/.probe-json/replace.json")" = 600

        jq -e '
          .plain == "user-custom"
          and .nested == "scalar-parent"
          and .migrated == "new"
          and .extra == "kept"
          and .allow == ["z", "b", "a"]
          and .deny == ["y"]
          and (has("removed") | not)
        ' "$HOME/.probe-json/warn.json"
        grep -F '.plain:' "$HOME/.agents/settings-warnings.log" >/dev/null
        grep -F 'parent .nested is "scalar-parent"' "$HOME/.agents/settings-warnings.log" >/dev/null
        if grep "$(printf '\033')" "$HOME/.agents/settings-warnings.log" summary.log; then
          echo "Expected plain text in the warnings file and the summary" >&2
          exit 1
        fi
        test "$(cat summary.log)" = "WARN: nix-agents: 2 settings conflict(s) kept the existing value; see $HOME/.agents/settings-warnings.log"

        printf '{"plain":null,"migrated":"other","allow":"scalar","deny":null}\n' > "$HOME/.probe-json/warn.json"
        ${jsonOnlyActivation} 2>/dev/null
        jq -e '.plain == null and .migrated == "other" and .allow == "scalar" and .deny == null' "$HOME/.probe-json/warn.json"
        grep -F '.plain: expected unset or "declared", got null' "$HOME/.agents/settings-warnings.log"
        grep -F '.migrated: expected "old" or "new", got "other"' "$HOME/.agents/settings-warnings.log"
        grep -F '.allow: expected an array, got "scalar"' "$HOME/.agents/settings-warnings.log"
        grep -F '.deny: expected an array, got null' "$HOME/.agents/settings-warnings.log"

        jq -e '.nested == {"key": "forced-by-overwrite"} and .empty == {} and .keep == 42' \
          "$HOME/.probe-json/overwrite-conflict.json"
        jq -e '. == {"allow": ["a"], "empty": {}, "only": true}' "$HOME/.probe-json/replace.json"

        rm -f "$HOME/.probe-json/replace.json"
        ln -s ${dummySource} "$HOME/.probe-json/replace.json"
        ${jsonOnlyActivation}
        test -f "$HOME/.probe-json/replace.json"
        test ! -L "$HOME/.probe-json/replace.json"
        test "$(stat -c '%a' "$HOME/.probe-json/replace.json")" = 644

        printf '{broken json' > "$HOME/.probe-json/warn.json"
        printf '{"a": 1,}' > "$HOME/.probe-json/overwrite-conflict.json"
        printf '{"stale":1}\n' > "$HOME/.probe-json/replace.json"
        if ${jsonOnlyActivation} 2>err.log; then
          echo "Expected malformed JSON to fail" >&2
          exit 1
        fi
        grep -F "$HOME/.probe-json/warn.json" err.log >/dev/null
        grep -F "$HOME/.probe-json/overwrite-conflict.json" err.log >/dev/null
        grep -F 'could not parse 2 managed file(s)' err.log >/dev/null
        jq -e '. == {"stale": 1}' "$HOME/.probe-json/replace.json"
        printf '{}\n' > "$HOME/.probe-json/overwrite-conflict.json"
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
      additive = probeType // {
        homeDir = ".additive";
        mcp = {
          format = "devin";
          key = "mcpServers";
          files = [ "mcp_config.json" ];
          exclusive = false;
        };
        files."mcp_config.json".onConflict = "overwrite";
      };
      additiveEmpty = probeType // {
        homeDir = ".additive-empty";
        mcp = {
          format = "devin";
          key = "mcpServers";
          files = [ "mcp_config.json" ];
          exclusive = false;
        };
        files."mcp_config.json".onConflict = "overwrite";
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
          "additive"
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

        mkdir -p "$HOME/.stdio-only" "$HOME/.additive" "$HOME/.additive-empty"
        for dir in .stdio-only .additive .additive-empty; do
          printf '{"mcpServers":{"byAgent":{"url":"u"},"localStdio":{"stale":true}}}\n' > "$HOME/$dir/mcp_config.json"
        done

        secretVal='sec"ret\val$literal__ok'
        printf '  %s \r\n\t' "$secretVal" > "$HOME/tok__dir/space key__1"
        printf '  \t\r\n' > "$HOME/tok__dir/empty_key"

        ${mcpTokensActivation} 2>token-warn.log

        test "$(stat -c '%a' "$HOME/.cursor/mcp.json")" = 600
        test "$(stat -c '%a' "$HOME/.claude/settings.json")" = 644
        test "$(stat -c '%a' "$HOME/.stdio-only/mcp_config.json")" = 644

        jq -e '.mcpServers | keys == ["localStdio"]' "$HOME/.stdio-only/mcp_config.json"
        jq -e '.mcpServers | .byAgent.url == "u" and .localStdio.args == ["--ok"] and (.localStdio | has("stale") | not)' \
          "$HOME/.additive/mcp_config.json"
        jq -e '.mcpServers | keys == ["byAgent", "localStdio"]' "$HOME/.additive-empty/mcp_config.json"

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
          # Opening both ends never blocks, and the reader sees no end of file, so it
          # stays alive, until this descriptor is closed.
          exec {fifo_fd}<> "$fifo"
          printf '%s' "$canary" >&"$fifo_fd"
          fail_fifo() {
            echo "$1" >&2
            kill "$res_pid" 2>/dev/null || true
            exit 1
          }
          in_resolver() {
            local pid=$1 key value ppid
            while [ "$pid" != "$res_pid" ]; do
              ppid=0
              while read -r key value; do
                if [ "$key" = PPid: ]; then ppid=$value; fi
              done 2>/dev/null < "/proc/$pid/status" || return 1
              [ "$ppid" -gt 1 ] || return 1
              pid=$ppid
            done
          }
          reader=""
          deadline=$((SECONDS + 30))
          while [ -z "$reader" ]; do
            [ "$SECONDS" -lt "$deadline" ] || fail_fifo "Resolver never opened the token file"
            for fd in /proc/[0-9]*/fd/*; do
              pid=''${fd#/proc/}
              pid=''${pid%%/*}
              if [ "$fd" -ef "$fifo" ] && [ "$pid" != "$$" ] && in_resolver "$pid"; then
                reader=$pid
                break
              fi
            done
            sleep 0.01
          done
          tr '\0' ' ' < "/proc/$reader/cmdline" | grep -F -- '--rawfile' >/dev/null \
            || fail_fifo "Token file was not read through --rawfile"
          for pdir in /proc/[0-9]*; do
            pid=''${pdir#/proc/}
            in_resolver "$pid" || continue
            if tr '\0' ' ' 2>/dev/null < "$pdir/cmdline" | grep -F "$canary" >/dev/null; then
              fail_fifo "Token canary leaked into process argv (pid=$pid)!"
            fi
          done
          exec {fifo_fd}>&-
          wait "$res_pid"
          jq -e --arg exp "Bearer $canary" '.Authorization == $exp' "$TMPDIR/fifo-out.json"
        fi

        touch "$out"
      '';

  mkShareHm =
    exclude:
    mkHome {
      types.probe = probeType // {
        share = {
          enable = true;
          dir = ".agents/.probe";
          inherit exclude;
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
  shareActPhase1 = mkActivationScript "agents-share-phase1" (mkShareHm [ "only-local.txt" ]);
  shareActPhase2 = mkActivationScript "agents-share-phase2" (mkShareHm [
    "only-local.txt"
    "secret-cred.json"
    "rel-secret.json"
    "private-dir"
  ]);

  # Instance directories whose backup names collide, and a history file in a subdirectory.
  nestedHistoryActivation = mkActivationScript "agents-share-nested-history" (mkHome {
    types.probe = probeType // {
      share = {
        enable = true;
        dir = ".agents/.probe";
        discard = [ "note" ];
        history.file = "logs/history.jsonl";
      };
    };
    instances = {
      "probe.a".dir = "team/a";
      "probe.b".dir = "team__a";
      "probe.c".dir = "_shared";
      "probe.d".dir = "team__a-2";
    };
  });

  shareReconcileCheck =
    pkgs.runCommand "agents-share-reconcile"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnugrep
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

        export HOME="$TMPDIR/nested-home"
        shared="$HOME/.agents/.probe"
        dirs=(team/a team__a _shared team__a-2)
        for i in "''${!dirs[@]}"; do
          mkdir -p "$HOME/''${dirs[$i]}/logs"
          printf '%s' "''${dirs[$i]}" > "$HOME/''${dirs[$i]}/note"
          printf '{"timestamp":%s}\n{"timestamp":9}\n' "$((4 - i))" > "$HOME/''${dirs[$i]}/logs/history.jsonl"
          printf '%s' "$i" > "$HOME/''${dirs[$i]}/logs/other.txt"
        done
        # The history behind a link stays where it is.
        mkdir -p "$HOME/outside"
        printf '{"timestamp":7}\n' > "$HOME/outside/history.jsonl"
        ln -sf "$HOME/outside/history.jsonl" "$HOME/_shared/logs/history.jsonl"

        DRY_RUN=1 ${nestedHistoryActivation} > nested-dry.log
        test "$(grep -c "and merge its history into $shared/logs/history.jsonl" nested-dry.log)" = 2

        ${nestedHistoryActivation}
        jq -sce 'map(.timestamp) == [1, 3, 4, 9]' "$shared/logs/history.jsonl"
        test "$(stat -c '%a' "$shared/logs/history.jsonl")" = 600
        jq -sce 'map(.timestamp) == [7]' "$HOME/outside/history.jsonl"
        broot=("$shared".backup-*)
        test "''${#broot[@]}" = 1
        test -f "''${broot[0]}/_shared/logs/history.jsonl"
        test "$(cat "''${broot[0]}/team__a/note")" = team/a
        test "$(cat "''${broot[0]}/team__a-3/note")" = team__a
        test "$(cat "''${broot[0]}/_shared-2/note")" = _shared
        test "$(cat "''${broot[0]}/team__a-2/note")" = team__a-2
        for dir in "''${dirs[@]}"; do
          test "$(readlink "$HOME/$dir/logs")" = "$shared/logs"
        done
        ${nestedHistoryActivation}
        dry=$(DRY_RUN=1 ${nestedHistoryActivation})
        test -z "$dry"

        touch "$out"
      '';

  mkUnshareHm =
    { shareEnable, twoShares }:
    mkHome {
      instructions = dummySource;
      types.probe = probeType // {
        share = {
          enable = shareEnable;
          backupKeep = 2;
        };
        files = {
          "policy.json" = {
            strategy = "link";
            settings.managed = true;
          };
          "settings.json".settings.theme = "dark";
        };
      };
      instances = {
        "probe.one" = { };
        "probe.two" = {
          share = twoShares;
          instructions = if twoShares || !shareEnable then null else otherInstructions;
        };
      };
    };
  otherInstructions = pkgs.writeText "other-instructions.md" "other\n";
  mkUnshareActivation = name: args: mkActivationScript name (mkUnshareHm args);
  unshareActs = {
    shared = mkUnshareActivation "agents-unshare-shared" {
      shareEnable = true;
      twoShares = true;
    };
    twoLeft = mkUnshareActivation "agents-unshare-two-left" {
      shareEnable = true;
      twoShares = false;
    };
    disabled = mkUnshareActivation "agents-unshare-disabled" {
      shareEnable = false;
      twoShares = true;
    };
  };
  # An instance directory at the default share.dir of a type without sharing.
  ownDirActivation = mkActivationScript "agents-own-dir-activation" (mkHome {
    types.probe = probeType;
    instances.probe = { };
    instances."probe.other" = { };
  });

  unshareAndBackupsCheck =
    pkgs.runCommand "agents-unshare-and-backups"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.findutils
          pkgs.jq
        ];
      }
      ''
        set -euo pipefail
        export HOME="$TMPDIR/unshare-home"
        one="$HOME/.agents/.probe.one"
        two="$HOME/.agents/.probe.two"
        shared="$HOME/.agents/.probe"
        mkdir -p "$one/projects" "$two" "$shared" "$HOME/outside"

        printf 'p' > "$one/projects/p.txt"
        printf 'n' > "$one/note.txt"
        chmod 0600 "$one/note.txt"
        printf 'e' > "$HOME/outside/ext.txt"
        ln -s "$HOME/outside/ext.txt" "$two/own-link"
        # home-manager's linkGeneration provides these links.
        ln -s ${dummySource} "$shared/AGENTS.md"
        ln -s ${dummySource} "$shared/policy.json"
        ln -s ../../outside/ext.txt "$shared/ext.txt"

        for stamp in 20200101-000000 20210101-000000 20210101-000000-2 20210101-000000-10; do
          mkdir "$shared.backup-$stamp"
        done
        mkdir "$shared.backup-mine"
        ${unshareActs.shared}
        test -d "$shared.backup-mine"
        test -d "$shared.backup-20210101-000000-10"
        test ! -e "$shared.backup-20210101-000000-2"
        test "$(find "$HOME/.agents" -maxdepth 1 -name '.probe.backup-2*' | wc -l)" = 2

        for name in projects note.txt settings.json AGENTS.md policy.json ext.txt; do
          test -L "$two/$name"
        done
        ln -s "$shared/gone.txt" "$two/gone.txt"

        DRY_RUN=1 ${unshareActs.twoLeft} > dry.log
        grep -F "would replace link $two/note.txt with a copy" dry.log
        test -L "$two/note.txt"

        ${unshareActs.twoLeft}
        test -L "$one/note.txt"
        for name in projects note.txt settings.json; do
          test -e "$two/$name"
          test ! -L "$two/$name"
        done
        test "$(cat "$two/projects/p.txt")" = p
        test "$(stat -c '%a' "$two/note.txt")" = 600
        jq -e '.theme == "dark"' "$two/settings.json"
        for name in AGENTS.md policy.json gone.txt; do
          test ! -e "$two/$name"
          test ! -L "$two/$name"
        done
        test "$(readlink "$two/ext.txt")" = "$HOME/outside/ext.txt"
        test "$(readlink "$two/own-link")" = "$HOME/outside/ext.txt"
        test "$(cat "$shared/note.txt")" = n

        printf 'changed' > "$two/note.txt"
        ${unshareActs.twoLeft}
        test "$(cat "$two/note.txt")" = changed
        test "$(cat "$shared/note.txt")" = n
        dry=$(DRY_RUN=1 ${unshareActs.twoLeft})
        test -z "$dry"

        ${unshareActs.disabled}
        test "$(cat "$one/note.txt")" = n
        test ! -L "$one/note.txt"
        test ! -L "$one/projects"
        test "$(cat "$two/note.txt")" = changed
        test "$(cat "$shared/note.txt")" = n
        test -z "$(find "$one" "$two" -name '.agents-unshare.*')"

        export HOME="$TMPDIR/own-dir-home"
        mkdir -p "$HOME/.agents/.probe/versions" "$HOME/.agents/.probe.other"
        printf 'v' > "$HOME/.agents/.probe/versions/1"
        ln -s versions/1 "$HOME/.agents/.probe/current"
        ln -s "$HOME/.agents/.probe/versions" "$HOME/.agents/.probe.other/versions"
        ${ownDirActivation}
        test "$(readlink "$HOME/.agents/.probe/current")" = versions/1
        test -L "$HOME/.agents/.probe.other/versions"

        touch "$out"
      '';

  dryRunCheck =
    pkgs.runCommand "agents-dry-run"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnugrep
          pkgs.jq
        ];
      }
      ''
        set -euo pipefail
        snapshot() {
          find "$HOME" -printf '%P %y %m %i %T@ %l\n' | sort
          find "$HOME" -type f -exec sha256sum {} + | sort
        }
        assert_dry() {
          snapshot > before
          DRY_RUN=1 "$1" > dry.log 2>dry-err.log
          snapshot > after
          cmp before after
        }

        export HOME="$TMPDIR/empty-home"
        mkdir -p "$HOME"
        for script in ${jsonOnlyActivation} ${tomlActivation} ${mcpTokensActivation} ${shareActPhase1} ${activation}; do
          assert_dry "$script"
          grep -F 'nix-agents: would create directory' dry.log >/dev/null
        done

        export HOME="$TMPDIR/token-home"
        mkdir -p "$HOME/tok__dir"
        printf 'DRY_SECRET' > "$HOME/tok__dir/space key__1"
        assert_dry ${mcpTokensActivation}
        if grep -F DRY_SECRET dry.log dry-err.log; then
          echo "Dry run printed a token" >&2
          exit 1
        fi
        ${mcpTokensActivation} 2>/dev/null
        assert_dry ${mcpTokensActivation}
        test ! -s dry.log

        export HOME="$TMPDIR/merge-home"
        mkdir -p "$HOME/.probe-json" "$HOME/.agents"
        printf '{"plain":"user"}\n' > "$HOME/.probe-json/warn.json"
        printf 'previous\n' > "$HOME/.agents/settings-warnings.log"
        assert_dry ${jsonOnlyActivation}
        grep -F "would merge settings into $HOME/.probe-json/warn.json" dry.log >/dev/null
        grep -F "would overwrite $HOME/.probe-json/replace.json" dry.log >/dev/null
        grep -F '.plain: expected unset or "declared", got "user"' dry.log >/dev/null

        export HOME="$TMPDIR/share-home"
        p1="$HOME/teamA/leaf"
        p2="$HOME/teamB/leaf"
        shared="$HOME/.agents/.probe"
        mkdir -p "$p1/sessions" "$p2/sessions" "$shared"
        printf '{"timestamp":1}\n' | tee "$p1/history.jsonl" > "$p2/history.jsonl"
        printf 'old' > "$p1/notes.txt"
        printf 'new' > "$p2/notes.txt"
        touch -d '2022-01-01T00:00:00Z' "$p1/notes.txt"
        printf 'x' > "$p1/drop-me.txt"
        assert_dry ${shareActPhase1}
        grep -F "would move $p1/sessions to $shared/sessions" dry.log >/dev/null
        grep -F "would back up $p2/sessions and merge it into $shared/sessions" dry.log >/dev/null
        grep -F "would back up $p2/history.jsonl and merge its history into $shared/history.jsonl" dry.log >/dev/null
        grep -F "would back up $p2/notes.txt and replace the older $shared/notes.txt with it" dry.log >/dev/null
        grep -F "would back up and discard $p1/drop-me.txt" dry.log >/dev/null
        ${shareActPhase1}
        assert_dry ${shareActPhase1}
        test ! -s dry.log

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
        environment.GREETING = ''say "100%" $HOME'';
      };
    };
  };
  darwinHm = mkHomeUncheckedWithPkgs (import pkgs.path { system = "aarch64-darwin"; }) {
    mcpServers.daemon = {
      url = "http://127.0.0.1:3888/mcp";
      service = {
        description = "Test MCP daemon";
        execStart = "/bin/true";
      };
    };
  };
  serviceWarnings =
    hmCfg: lib.filter (lib.hasInfix "mcpServers.daemon.service") hmCfg.config.warnings;
  systemdCheck =
    if pkgs.stdenv.hostPlatform.isLinux then
      let
        svc = hm.config.systemd.user.services."daemon-mcp".Service;
      in
      svc.Restart == "on-failure"
      && svc.RestartSec == "2s"
      && svc.Environment == [ ''"GREETING=say \"100%%\" $HOME"'' ]
      && serviceWarnings hm == [ ]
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
assert systemdCheck || throw "Unexpected systemd user service definition";
assert
  builtins.length (serviceWarnings darwinHm) == 1
  || throw "Expected a warning for mcpServers.<name>.service on Darwin";
{
  validation = pkgs.writeText "agents-validation-cases" (
    lib.concatStringsSep "\n" (checkedAssertionCases ++ checkedTypeErrorCases ++ moduleInterfaceChecks)
  );
  mcp-render = mcpRenderCheck;
  merge-and-formats = mergeAndFormatsCheck;
  mcp-and-tokens = mcpAndTokensCheck;
  share-reconcile = shareReconcileCheck;
  unshare-and-backups = unshareAndBackupsCheck;
  dry-run = dryRunCheck;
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
