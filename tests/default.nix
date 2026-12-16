{
  pkgs,
  homeManager,
  module,
  home,
}:
let
  inherit (pkgs) lib;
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
  mkHome =
    config:
    homeManager.lib.homeManagerConfiguration {
      inherit pkgs;
      modules = [
        module
        home
        {
          programs.agents = {
            enable = true;
          }
          // config;
        }
      ];
    };
  cases = {
    unknownType = {
      instances."unknown.personal" = { };
    };
    invalidInstance = {
      types.probe = probeType;
      instances."probe..personal" = { };
    };
    duplicateExecutable = {
      types.probe = probeType;
      instances."probe.personal".extraWrappers."probe.personal" = { };
      aliases."probe.personal" = "probe.other";
    };
    invalidAlias = {
      aliases."invalid/name" = "/bin/false";
    };
    unsafePath = {
      baseDir = "../other";
    };
    overlappingDirs = {
      types.probe = probeType;
      instances."probe.first".dir = "agents/first";
      instances."probe.second".dir = "agents/first/second";
    };
    invalidEnvName = {
      types.probe = probeType;
      instances."probe.personal".env."NOT-NAME" = "invalid";
    };
    envOverride = {
      types.probe = probeType;
      instances."probe.personal".env.PROBE_CONFIG_DIR = "invalid";
    };
    invalidTypeEnv = {
      types.probe = probeType // {
        envVar = "NO-HYPHENS";
      };
      instances."probe.personal" = { };
    };
    missingExecutable = {
      types.probe = { inherit (probeType) envVar; };
      instances."probe.personal" = { };
    };
    missingMcpFile = {
      types.probe = probeType // {
        mcp = {
          format = "codex";
          key = "mcp_servers";
          files = [ "missing.toml" ];
        };
      };
    };
  };
  invalidCases = lib.mapAttrsToList (
    name: config:
    let
      hm = mkHome config;
    in
    if !(builtins.tryEval hm.activationPackage.drvPath).success then
      name
    else
      throw "Expected nix-agents to reject test case ${name}"
  ) cases;

  instanceDir = "agent state/profile's $literal";
  otherDir = "agent state/other profile";
  sharedDir = "agent state/shared's $literal";
  prefs = "prefs's $literal.json";
  commonFile = "nested directory/common's $literal.txt";
  label = "a profile's \"quoted\" label with $literal *";
  literalArg = "two words * with 'quotes' and $literal";
  hm = mkHome {
    types.probe = probeType // {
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
    };
    aliases."probe.alias" = "probe.personal";
    aliases."probe.disabled" = "probe.other";
  };
  wrapperNames = [
    "probe.personal"
    "probe.alternate"
    "probe.other"
    "probe.alias"
    "probe.disabled"
  ];
  wrappers = lib.filter (drv: builtins.elem (lib.getName drv) wrapperNames) hm.config.home.packages;
  activation = pkgs.writeShellScript "agents-test-activation" (
    "set -euo pipefail\n"
    + lib.concatMapStringsSep "\n" (name: hm.config.home.activation.${name}.data) [
      "agentsDirs"
      "agentsCommon"
      "agentsShare"
      "agentsFiles"
    ]
  );
in
{
  validation = pkgs.writeText "agents-validation-cases" (lib.concatStringsSep "\n" invalidCases);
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
        export PATH=${lib.makeBinPath wrappers}:"$PATH"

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

        # A file/directory collision must not remove the unshared local directory.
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
