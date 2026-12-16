{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.agents;
  agentsLib = import ./lib.nix { inherit lib; };
  mcpLib = import ./mcp.nix { inherit lib; };
  mkShare = import ./share.nix { inherit pkgs lib; };
  formats = {
    json = pkgs.formats.json { };
    toml = pkgs.formats.toml { };
  };
  homeDirectory = config.home.homeDirectory;

  instancesOf = typeName: lib.filterAttrs (_: inst: inst.type == typeName) cfg.instances;
  sharedInstancesOf =
    typeName:
    lib.filterAttrs (_: inst: cfg.types.${typeName}.share.enable && inst.share) (instancesOf typeName);
  knownInstances = lib.filterAttrs (_: inst: cfg.types ? ${inst.type}) cfg.instances;
  standaloneInstances = lib.filterAttrs (
    _: inst: !(cfg.types.${inst.type}.share.enable && inst.share)
  ) knownInstances;
  sharingTypes = lib.filterAttrs (_: t: t.share.enable) cfg.types;
  homePath = agentsLib.homePath;

  configDirsOf =
    t: lib.optional (t.homeDir != null) t.homeDir ++ lib.optional t.share.enable t.share.dir;

  configScopedNames = t: lib.attrNames (lib.filterAttrs (_: f: f.scope == "config") t.files);

  fileTargets =
    typeName: t: fileName: file:
    let
      dirs =
        if file.scope == "config" then
          configDirsOf t
        else
          lib.mapAttrsToList (_: inst: inst.dir) (instancesOf typeName);
    in
    map (dir: "${dir}/${fileName}") dirs ++ file.extraTargets;

  fileSettings =
    typeName: t: fileName: file: target:
    let
      base =
        if lib.isFunction file.settings then
          file.settings { dir = dirOf "${homeDirectory}/${target}"; }
        else
          file.settings;
      servers = mcpLib.render {
        inherit (t.mcp) format;
        inherit typeName;
      } cfg.mcpServers;
    in
    if t.mcp != null && builtins.elem fileName t.mcp.files then
      base // { ${t.mcp.key} = agentsLib.force servers; }
    else
      base;

  storeName = s: lib.strings.sanitizeDerivationName "agents-${s}";

  generated =
    typeName: t: fileName: file: target:
    if file.source != null then
      file.source
    else
      formats.${file.format}.generate (storeName "${typeName}-${fileName}") (
        agentsLib.resolve (fileSettings typeName t fileName file target)
      );

  agentsResolveTokens = pkgs.writeShellScript "agents-resolve-tokens" ''
    set -euo pipefail
    json=$(${pkgs.coreutils}/bin/cat)
    paths=$(printf '%s' "$json" | ${lib.getExe pkgs.jq} -r '
      [.. | strings | select(contains("__NIX_AGENTS_BEARER_TOKEN_FILE__:"))]
      | map(split("__NIX_AGENTS_BEARER_TOKEN_FILE__:")[1] | split("__")[0])
      | unique[]
    ' 2>/dev/null || true)
    if [ -z "$paths" ]; then
      printf '%s' "$json"
      exit 0
    fi
    while IFS= read -r raw_path; do
      [ -z "$raw_path" ] && continue
      resolved_path=$raw_path
      case "$resolved_path" in
        "~/"*) resolved_path="$HOME/''${resolved_path#"~/"}" ;;
      esac
      if [ ! -r "$resolved_path" ]; then
        printf 'WARN: nix-agents: bearerTokenFile %s is not readable; keeping placeholder\n' "$resolved_path" >&2
        continue
      fi
      token=$(${pkgs.coreutils}/bin/tr -d ' \t\r\n' < "$resolved_path")
      marker="__NIX_AGENTS_BEARER_TOKEN_FILE__:''${raw_path}__"
      json=$(printf '%s' "$json" | ${lib.getExe pkgs.jq} --arg m "$marker" --arg t "$token" '
        walk(if type == "string" then (split($m) | join($t)) else . end)
      ')
    done <<< "$paths"
    printf '%s' "$json"
  '';

  agentsMerge = pkgs.writeShellScript "agents-merge" ''
    set -euo pipefail
    format=$1
    target=$2
    ops=$3
    label=$4
    warnFile=$5
    hasSecrets=$6
    ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$target")"
    if [ ! -f "$target" ] || [ ! -s "$target" ]; then
      current='{}'
    elif [ "$format" = toml ]; then
      current=$(${lib.getExe pkgs.yq-go} -p toml -o json "$target")
    else
      current=$(${pkgs.coreutils}/bin/cat "$target")
    fi
    out=$(printf '%s' "$current" \
      | ${lib.getExe pkgs.jq} --slurpfile ops "$ops" --arg label "$label" --arg target "$target" -f ${./merge.jq})
    tmp=$(${pkgs.coreutils}/bin/mktemp "$(${pkgs.coreutils}/bin/dirname "$target")/.agents-merge.XXXXXX")
    warnings=$(printf '%s' "$out" | ${lib.getExe pkgs.jq} -r '.warnings[]')
    if [ -n "$warnings" ]; then
      printf '%s\n' "$warnings" >> "$warnFile"
    fi
    result=$(printf '%s' "$out" | ${lib.getExe pkgs.jq} '.result')
    if [ "$hasSecrets" = 1 ]; then
      result=$(printf '%s' "$result" | ${agentsResolveTokens})
      mode=0600
    else
      mode=0644
    fi
    if [ "$format" = toml ]; then
      printf '%s' "$result" \
        | ${pkgs.remarshal}/bin/remarshal -f json -t toml > "$tmp"
    else
      printf '%s' "$result" > "$tmp"
    fi
    ${pkgs.coreutils}/bin/chmod "$mode" "$tmp"
    ${pkgs.coreutils}/bin/mv -T "$tmp" "$target"
  '';

  agentsOverwrite = pkgs.writeShellScript "agents-overwrite" ''
    set -euo pipefail
    format=$1
    target=$2
    src=$3
    hasSecrets=$4
    ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$target")"
    if [ "$hasSecrets" = 1 ]; then
      tmp=$(${pkgs.coreutils}/bin/mktemp "$(${pkgs.coreutils}/bin/dirname "$target")/.agents-overwrite.XXXXXX")
      if [ "$format" = toml ]; then
        ${lib.getExe pkgs.yq-go} -p toml -o json "$src" \
          | ${agentsResolveTokens} \
          | ${pkgs.remarshal}/bin/remarshal -f json -t toml > "$tmp"
      else
        ${agentsResolveTokens} < "$src" > "$tmp"
      fi
      ${pkgs.coreutils}/bin/chmod 0600 "$tmp"
      ${pkgs.coreutils}/bin/rm -f "$target"
      ${pkgs.coreutils}/bin/mv -T "$tmp" "$target"
    else
      ${pkgs.coreutils}/bin/rm -f "$target"
      ${pkgs.coreutils}/bin/install -m 0644 "$src" "$target"
    fi
  '';

  hasTokenFileFor =
    typeName: t: fileName:
    t.mcp != null
    && t.mcp.format != "claude"
    && builtins.elem fileName t.mcp.files
    && lib.any (srv: srv.bearerTokenFile != null && builtins.elem typeName srv.enableFor) (
      lib.attrValues cfg.mcpServers
    );

  activationFor =
    typeName: t: fileName: file: target:
    let
      path = homePath target;
      hasSecrets = if hasTokenFileFor typeName t fileName then "1" else "0";
      ops = pkgs.writeText "${storeName "${typeName}-${fileName}"}-ops.json" (
        builtins.toJSON (agentsLib.flatten file.onConflict (fileSettings typeName t fileName file target))
      );
    in
    if file.strategy == "merge" then
      ''${agentsMerge} ${file.format} ${path} ${ops} ${lib.escapeShellArg "${typeName} settings"} "$warnFile" ${hasSecrets}''
    else
      "${agentsOverwrite} ${file.format} ${path} ${
        generated typeName t fileName file target
      } ${hasSecrets}";

  perTarget =
    f:
    lib.concatLists (
      lib.mapAttrsToList (
        typeName: t:
        lib.concatLists (
          lib.mapAttrsToList (
            fileName: file:
            map (target: f typeName t fileName file target) (fileTargets typeName t fileName file)
          ) t.files
        )
      ) cfg.types
    );

  linkedFiles = lib.listToAttrs (
    lib.filter (x: x != null) (
      perTarget (
        typeName: t: fileName: file: target:
        if file.strategy == "link" then
          lib.nameValuePair target { source = generated typeName t fileName file target; }
        else
          null
      )
    )
  );

  activeFiles = lib.filter (x: x != null) (
    perTarget (
      typeName: t: fileName: file: target:
      if file.strategy != "link" then activationFor typeName t fileName file target else null
    )
  );

  instructionFiles =
    lib.optionalAttrs (cfg.instructions != null) (
      {
        "${cfg.common.dir}/${cfg.common.instructionsFile}".source = cfg.instructions;
      }
      // lib.mapAttrs' (
        _: t: lib.nameValuePair "${t.share.dir}/${t.instructionsFile}" { source = cfg.instructions; }
      ) (lib.filterAttrs (_: t: t.share.enable) cfg.types)
    )
    //
      lib.mapAttrs'
        (
          _: inst:
          lib.nameValuePair "${inst.dir}/${cfg.types.${inst.type}.instructionsFile}" {
            source = if inst.instructions != null then inst.instructions else cfg.instructions;
          }
        )
        (
          lib.filterAttrs (_: inst: inst.instructions != null || cfg.instructions != null) standaloneInstances
        );

  mkWrapper =
    {
      name,
      executable,
      envVar,
      dir,
      env,
      extraArgs,
      makeWrapperArgs,
    }:
    let
      args = [
        "--run"
        "export ${envVar}=${homePath dir}"
      ]
      ++ lib.concatLists (
        lib.mapAttrsToList (key: value: [
          "--set"
          key
          value
        ]) env
      )
      ++ lib.concatMap (arg: [
        "--add-flag"
        arg
      ]) extraArgs
      ++ makeWrapperArgs;
    in
    pkgs.runCommand name { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
      makeWrapper ${lib.escapeShellArg executable} "$out/bin/${name}" ${lib.escapeShellArgs args}
    '';

  wrapperPackages = lib.concatLists (
    lib.mapAttrsToList (
      name: inst:
      let
        t = cfg.types.${inst.type};
      in
      lib.optional inst.wrapper.enable (mkWrapper {
        inherit name;
        inherit (t) executable envVar;
        inherit (inst) dir env extraArgs;
        inherit (inst.wrapper) makeWrapperArgs;
      })
      ++ lib.mapAttrsToList (
        exeName: w:
        mkWrapper {
          name = exeName;
          executable = if w.executable != null then w.executable else t.executable;
          inherit (t) envVar;
          inherit (inst) dir env extraArgs;
          inherit (w) makeWrapperArgs;
        }
      ) inst.extraWrappers
    ) knownInstances
  );

  validationAssertions = import ./validation.nix {
    inherit
      lib
      cfg
      sharingTypes
      knownInstances
      ;
  };
in
{
  imports = [ ./options.nix ];

  config = lib.mkMerge [
    {
      _module.args.agentsLib = {
        inherit (agentsLib) force delete migrate;
      };
    }
    (lib.mkIf cfg.enable {
      assertions =
        validationAssertions
        ++ lib.mapAttrsToList (name: inst: {
          assertion = !(cfg.types.${inst.type}.share.enable && inst.share) || inst.instructions == null;
          message = "programs.agents.instances.${name}: instructions of a shared instance come from programs.agents.instructions";
        }) knownInstances
        ++ lib.mapAttrsToList (name: srv: {
          assertion = (srv.url == null) != (srv.command == null);
          message = "programs.agents.mcpServers.${name}: set exactly one of url and command";
        }) cfg.mcpServers
        ++ lib.concatLists (
          lib.mapAttrsToList (
            name: srv:
            map (typeName: {
              assertion = cfg.types ? ${typeName} && cfg.types.${typeName}.mcp != null;
              message = "programs.agents.mcpServers.${name}.enableFor: type '${typeName}' has no mcp output";
            }) srv.enableFor
          ) cfg.mcpServers
        )
        ++ lib.concatLists (
          lib.mapAttrsToList (
            typeName: t:
            lib.mapAttrsToList (fileName: file: {
              assertion = !(file.strategy == "link" && hasTokenFileFor typeName t fileName);
              message = "programs.agents.types.${typeName}.files.${fileName}: bearerTokenFile cannot be resolved with strategy = \"link\"; use \"merge\" or \"overwrite\"";
            }) t.files
          ) cfg.types
        )
        ++ lib.concatLists (
          lib.mapAttrsToList (
            typeName: t:
            lib.mapAttrsToList (fileName: file: {
              assertion = file.source == null || file.strategy != "merge";
              message = "programs.agents.types.${typeName}.files.${fileName}: source cannot be merged";
            }) t.files
          ) cfg.types
        );

      home.packages =
        wrapperPackages
        ++ lib.filter (p: p != null) (lib.mapAttrsToList (_: t: t.package) cfg.types)
        ++ lib.mapAttrsToList (
          name: target: pkgs.writeShellScriptBin name ''exec -- ${lib.escapeShellArg target} "$@"''
        ) cfg.aliases;

      home.file = instructionFiles // linkedFiles;

      home.activation.agentsDirs = lib.hm.dag.entryAfter [ "writeBoundary" ] (
        lib.concatMapStringsSep "\n" (dir: "mkdir -p ${homePath dir}") (
          [
            cfg.baseDir
            cfg.common.dir
          ]
          ++ lib.mapAttrsToList (_: t: t.share.dir) sharingTypes
          ++ lib.mapAttrsToList (_: inst: inst.dir) cfg.instances
        )
      );

      home.activation.agentsCommon =
        lib.hm.dag.entryAfter
          [
            "writeBoundary"
            "agentsDirs"
          ]
          (
            lib.concatMapStringsSep "\n" (
              f:
              let
                path = homePath "${cfg.common.dir}/${f}";
              in
              ''
                if [ ! -f ${path} ]; then
                  mkdir -p "$(dirname ${path})"
                  touch ${path}
                fi
              ''
            ) cfg.common.ensureFiles
            + lib.concatMapStringsSep "\n" (
              d: "mkdir -p ${homePath "${cfg.common.dir}/${d}"}"
            ) cfg.common.directories
          );

      home.activation.agentsShare =
        lib.hm.dag.entryAfter
          [
            "writeBoundary"
            "agentsDirs"
          ]
          (
            lib.concatStrings (
              lib.mapAttrsToList (
                typeName: t:
                let
                  instructions = lib.optional (cfg.instructions != null) t.instructionsFile;
                in
                mkShare {
                  sharedDir = t.share.dir;
                  profileDirs = lib.mapAttrsToList (_: inst: inst.dir) (sharedInstancesOf typeName);
                  inherit (t.share) exclude history keepFirst;
                  forceLinks = lib.unique (t.share.forceLinks ++ instructions ++ configScopedNames t);
                  discard = lib.unique (t.share.discard ++ instructions);
                }
              ) sharingTypes
            )
          );

      home.activation.agentsFiles =
        lib.hm.dag.entryAfter
          [
            "writeBoundary"
            "agentsDirs"
            "agentsShare"
          ]
          ''
            warnFile=${homePath cfg.warningsFile}
            mkdir -p "$(dirname "$warnFile")"
            rm -f "$warnFile"
            ${lib.concatStringsSep "\n" activeFiles}
          '';

      programs.zsh.initContent = lib.mkIf (cfg.zshFunctions != { }) (
        lib.mkAfter (
          lib.concatStrings (
            lib.mapAttrsToList (name: body: ''
              ${name}() {
                ${body} "$@"
              }
            '') cfg.zshFunctions
          )
        )
      );

      systemd.user.services = lib.mkIf pkgs.stdenv.hostPlatform.isLinux (
        lib.mapAttrs' (
          name: srv:
          lib.nameValuePair "${name}-mcp" {
            Unit.Description = srv.service.description;
            Service = {
              ExecStart = srv.service.execStart;
              Restart = "on-failure";
            };
            Install.WantedBy = [ "default.target" ];
          }
        ) (lib.filterAttrs (_: srv: srv.service != null) cfg.mcpServers)
      );
    })
  ];
}
