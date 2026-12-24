{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.agents;
  agentsLib = import ./lib.nix { inherit lib; };
  mcpLib = import ./mcp.nix { inherit lib pkgs; };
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

  overlaps = a: b: a == b || lib.hasPrefix "${a}/" b || lib.hasPrefix "${b}/" a;
  otherDirs =
    lib.mapAttrsToList (_: inst: inst.dir) cfg.instances
    ++ lib.concatMap (t: lib.optional (t.homeDir != null) t.homeDir) (lib.attrValues cfg.types);
  # Instances whose links into the type's shared directory become copies. A disabled
  # shared directory that is another managed directory never held a shared copy.
  unsharedInstancesOf =
    typeName:
    let
      t = cfg.types.${typeName};
    in
    if !t.share.enable && lib.any (overlaps t.share.dir) otherDirs then
      { }
    else
      lib.filterAttrs (_: inst: !(t.share.enable && inst.share)) (instancesOf typeName);
  shareStepTypes = lib.filterAttrs (
    typeName: t: t.share.enable || unsharedInstancesOf typeName != { }
  ) cfg.types;

  configDirsOf =
    t:
    lib.unique (lib.optional (t.homeDir != null) t.homeDir ++ lib.optional t.share.enable t.share.dir);

  configScopedNames = t: lib.attrNames (lib.filterAttrs (_: f: f.scope == "config") t.files);
  instanceScopedNames =
    t:
    map (name: builtins.head (lib.splitString "/" name)) (
      lib.attrNames (lib.filterAttrs (_: f: f.scope == "instances") t.files)
    );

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

  declaredSettings =
    file: target:
    if lib.isFunction file.settings then
      file.settings { dir = dirOf "${homeDirectory}/${target}"; }
    else
      file.settings;

  receivesServers = t: fileName: t.mcp != null && builtins.elem fileName t.mcp.files;

  declaresMcpKey =
    typeName: t: fileName: file:
    receivesServers t fileName
    && lib.any (target: declaredSettings file target ? ${t.mcp.key}) (
      fileTargets typeName t fileName file
    );

  fileSettings =
    typeName: t: fileName: file: target:
    let
      base = declaredSettings file target;
      servers = mcpLib.render {
        inherit (t.mcp) format;
        inherit typeName;
      } cfg.mcpServers;
    in
    if !receivesServers t fileName then
      base
    else if t.mcp.exclusive then
      base // { ${t.mcp.key} = agentsLib.force servers; }
    else
      base
      // lib.optionalAttrs (servers != { }) {
        ${t.mcp.key} = lib.mapAttrs (_: agentsLib.force) servers;
      };

  storeName = s: lib.strings.sanitizeDerivationName "agents-${s}";

  generated =
    typeName: t: fileName: file: target:
    if file.source != null then
      file.source
    else
      formats.${file.format}.generate (storeName "${typeName}-${fileName}") (
        agentsLib.resolve (fileSettings typeName t fileName file target)
      );

  jq = lib.getExe pkgs.jq;
  cat = lib.getExe' pkgs.coreutils "cat";
  chmod = lib.getExe' pkgs.coreutils "chmod";
  cmp = lib.getExe' pkgs.diffutils "cmp";
  dirname = lib.getExe' pkgs.coreutils "dirname";
  mkdir = lib.getExe' pkgs.coreutils "mkdir";
  mktemp = lib.getExe' pkgs.coreutils "mktemp";
  mv = lib.getExe' pkgs.coreutils "mv";
  readlink = lib.getExe' pkgs.coreutils "readlink";
  realpath = lib.getExe' pkgs.coreutils "realpath";
  rm = lib.getExe' pkgs.coreutils "rm";
  stat = lib.getExe' pkgs.coreutils "stat";
  touch = lib.getExe' pkgs.coreutils "touch";
  wc = lib.getExe' pkgs.coreutils "wc";

  # The scripts run as child processes and read DRY_RUN from their environment.
  exportDryRun = "if [[ -v DRY_RUN ]]; then export DRY_RUN; fi\n";

  agentsEnsure = pkgs.writeShellScript "agents-ensure" ''
    set -euo pipefail
    kind=$1
    path=$2
    if [ "$kind" = directory ] && [ -d "$path" ]; then
      exit 0
    elif [ "$kind" = file ] && [ -f "$path" ]; then
      exit 0
    elif [[ -v DRY_RUN ]]; then
      printf 'nix-agents: would create %s %s\n' "$kind" "$path"
    elif [ "$kind" = directory ]; then
      ${mkdir} -p "$path"
    else
      ${mkdir} -p "$(${dirname} "$path")"
      ${touch} "$path"
    fi
  '';

  agentsResolveTokens = pkgs.writeShellScript "agents-resolve-tokens" ''
    set -euo pipefail
    tokenMap=''${1:-}
    json=$(${cat})
    if [ -z "$tokenMap" ] || [ ! -f "$tokenMap" ]; then
      printf '%s' "$json"
      exit 0
    fi
    stripFilter='
      def strip_marker($m):
        if type == "object" then
          with_entries(
            if (.value | type) == "string" and (.value | contains($m)) then
              empty
            elif ((.key == "headers" or .key == "http_headers") and (.value | type) == "object" and (.value | any(.[]; type == "string" and contains($m)))) then
              .value |= strip_marker($m)
              | select(.value != {})
            else
              .value |= strip_marker($m)
            end
          )
        elif type == "array" then
          map(
            if type == "string" and contains($m) then
              empty
            else
              strip_marker($m)
            end
          )
        else
          .
        end;
      strip_marker($m)
    '
    count=$(${jq} 'length' "$tokenMap")
    i=0
    while [ "$i" -lt "$count" ]; do
      raw_path=$(${jq} -j --argjson i "$i" '.[$i].path, "x"' "$tokenMap")
      raw_path=''${raw_path%x}
      marker=$(${jq} -j --argjson i "$i" '.[$i].placeholder, "x"' "$tokenMap")
      marker=''${marker%x}
      i=$((i + 1))
      resolved_path=$raw_path
      case "$resolved_path" in
        "~") resolved_path="''${HOME:?HOME must be set}" ;;
        "~/"*) resolved_path="''${HOME:?HOME must be set}/''${resolved_path#"~/"}" ;;
      esac
      if [ ! -r "$resolved_path" ] || [ -d "$resolved_path" ]; then
        printf 'WARN: nix-agents: bearerTokenFile %s is not readable; omitting unresolved credential\n' "$resolved_path" >&2
        json=$(printf '%s' "$json" | ${jq} --arg m "$marker" "$stripFilter")
        continue
      fi
      if ! next_json=$(printf '%s' "$json" | ${jq} --arg m "$marker" --rawfile t "$resolved_path" '
        ($t | gsub("[ \t\r\n]"; "")) as $tok
        | if ($tok | length) == 0 then
            error("empty token")
          else
            walk(if type == "string" then (split($m) | join($tok)) else . end)
          end
      ' 2>/dev/null); then
        printf 'WARN: nix-agents: bearerTokenFile %s is empty; omitting unresolved credential\n' "$resolved_path" >&2
        json=$(printf '%s' "$json" | ${jq} --arg m "$marker" "$stripFilter")
        continue
      fi
      json=$next_json
    done
    printf '%s' "$json"
  '';

  modeDetectionSnippet = ''
    is_regular=0
    existing_mode=""
    if [ -f "$target" ] && [ ! -L "$target" ]; then
      is_regular=1
      existing_mode=$(${stat} -c '%a' "$target")
    elif [ -L "$target" ] && [ -f "$target" ]; then
      resolved_link=$(${realpath} "$target" 2>/dev/null || true)
      case "$resolved_link" in
        ${lib.escapeShellArg "${builtins.storeDir}/"}*) existing_mode=0644 ;;
        *) existing_mode=$(${stat} -L -c '%a' "$target") ;;
      esac
    fi

    if [ "$hasSecrets" = 1 ]; then
      mode=0600
    elif [ -n "$existing_mode" ]; then
      mode=$existing_mode
    else
      mode=0644
    fi
  '';

  mkAgentsMerge =
    format:
    let
      isToml = format == "toml";
      yq = lib.getExe pkgs.yq-go;
      remarshal = lib.getExe pkgs.remarshal;
      parseInput =
        if isToml then
          ''
            if ! raw_json=$(${yq} -p toml -o json "$target" 2>/dev/null) \
              || ! parsed=$(printf '%s' "$raw_json" | ${jq} -sc '
                if length == 0 or . == [null] then
                  { doc: {}, validRepr: true }
                elif length == 1 and (.[0] | type) == "object" then
                  { doc: .[0], validRepr: true }
                else
                  error("top-level value must be an object")
                end
              ' 2>/dev/null); then
              printf 'ERROR: nix-agents: failed to parse toml file: %s\n' "$target" >&2
              return 1
            fi
            current=$(printf '%s' "$parsed" | ${jq} -c '.doc')
            valid_repr=1
          ''
        else
          ''
            if ! parsed=$(${jq} -sc '
              if length == 0 or . == [null] then
                { doc: {}, validRepr: false }
              elif length == 1 and (.[0] | type) == "object" then
                { doc: .[0], validRepr: true }
              else
                error("top-level value must be an object")
              end
            ' "$target" 2>/dev/null); then
              printf 'ERROR: nix-agents: failed to parse json file: %s\n' "$target" >&2
              return 1
            fi
            current=$(printf '%s' "$parsed" | ${jq} -c '.doc')
            if [ "$(printf '%s' "$parsed" | ${jq} -r '.validRepr')" = true ]; then
              valid_repr=1
            fi
          '';
      writeOutput =
        if isToml then
          ''
            printf '%s' "$result" | ${remarshal} -f json -t toml > "$tmp"
          ''
        else
          ''
            printf '%s\n' "$result" > "$tmp"
          '';
    in
    pkgs.writeShellScript "agents-merge-${format}" ''
      set -euo pipefail

      parse_target() {
        valid_repr=0
        if [ ! -e "$target" ]; then
          current='{}'
        elif [ ! -f "$target" ]; then
          printf 'ERROR: nix-agents: failed to parse %s file: %s\n' ${lib.escapeShellArg format} "$target" >&2
          return 1
        else
          ${parseInput}
        fi
      }

      if [ "$1" = --check ]; then
        target=$2
        parse_target || exit 1
        exit 0
      fi

      target=$1
      ops=$2
      label=$3
      warnFile=$4
      hasSecrets=$5
      tokenMap=''${6:-}
      tmp=""
      cleanup() {
        if [ -n "$tmp" ]; then
          ${rm} -f "$tmp"
        fi
      }
      trap cleanup EXIT

      ${modeDetectionSnippet}
      parse_target || exit 1

      out=$(printf '%s' "$current" \
        | ${jq} --slurpfile ops "$ops" --arg label "$label" --arg target "$target" -f ${./merge.jq})
      warnings=$(printf '%s' "$out" | ${jq} -r '.warnings[]')
      if [ -n "$warnings" ]; then
        if [[ -v DRY_RUN ]]; then
          printf '%s\n' "$warnings"
        else
          printf '%s\n' "$warnings" >> "$warnFile"
        fi
      fi
      result=$(printf '%s' "$out" | ${jq} '.result')
      if [ "$hasSecrets" = 1 ]; then
        result=$(printf '%s' "$result" | ${agentsResolveTokens} "$tokenMap")
      fi

      if [ "$is_regular" = 1 ] && [ "$valid_repr" = 1 ] && [ "$((8#$existing_mode))" -eq "$((8#$mode))" ]; then
        cur_norm=$(printf '%s' "$current" | ${jq} -Sc '.')
        res_norm=$(printf '%s' "$result" | ${jq} -Sc '.')
        if [ "$cur_norm" = "$res_norm" ]; then
          exit 0
        fi
      fi

      if [[ -v DRY_RUN ]]; then
        printf 'nix-agents: would merge settings into %s\n' "$target"
        exit 0
      fi

      ${mkdir} -p "$(${dirname} "$target")"
      tmp=$(${mktemp} "$(${dirname} "$target")/.agents-merge.XXXXXX")
      ${writeOutput}
      ${chmod} "$mode" "$tmp"
      ${mv} -f -T "$tmp" "$target"
      tmp=""
    '';

  agentsMerge = {
    json = mkAgentsMerge "json";
    toml = mkAgentsMerge "toml";
  };

  mkAgentsOverwrite =
    format:
    let
      isToml = format == "toml";
      yq = lib.getExe pkgs.yq-go;
      remarshal = lib.getExe pkgs.remarshal;
      resolveSecretBody =
        if isToml then
          ''
            if ! raw_json=$(${yq} -p toml -o json "$src" 2>/dev/null); then
              printf 'ERROR: nix-agents: failed to parse toml file: %s\n' "$src" >&2
              exit 1
            fi
            printf '%s' "$raw_json" \
              | ${agentsResolveTokens} "$tokenMap" \
              | ${remarshal} -f json -t toml
          ''
        else
          ''
            ${agentsResolveTokens} "$tokenMap" < "$src"
          '';
    in
    pkgs.writeShellScript "agents-overwrite-${format}" ''
      set -euo pipefail
      target=$1
      src=$2
      hasSecrets=$3
      tokenMap=''${4:-}
      tmp=""
      cleanup() {
        if [ -n "$tmp" ]; then
          ${rm} -f "$tmp"
        fi
      }
      trap cleanup EXIT

      render() {
        if [ "$hasSecrets" = 1 ]; then
          ${resolveSecretBody}
        else
          ${cat} "$src"
        fi
      }

      ${modeDetectionSnippet}

      if [[ -v DRY_RUN ]]; then
        if [ "$is_regular" = 1 ] && [ "$((8#$existing_mode))" -eq "$((8#$mode))" ] && render | ${cmp} -s - "$target"; then
          exit 0
        fi
        printf 'nix-agents: would overwrite %s\n' "$target"
        exit 0
      fi

      ${mkdir} -p "$(${dirname} "$target")"
      tmp=$(${mktemp} "$(${dirname} "$target")/.agents-overwrite.XXXXXX")
      render > "$tmp"

      if [ "$is_regular" = 1 ] && [ "$((8#$existing_mode))" -eq "$((8#$mode))" ] && ${cmp} -s "$tmp" "$target"; then
        exit 0
      fi

      ${chmod} "$mode" "$tmp"
      ${mv} -f -T "$tmp" "$target"
      tmp=""
    '';

  agentsOverwrite = {
    json = mkAgentsOverwrite "json";
    toml = mkAgentsOverwrite "toml";
  };

  tokenSpecsFor =
    typeName: t: fileName:
    if t.mcp != null && t.mcp.format != "claude" && builtins.elem fileName t.mcp.files then
      let
        paths = lib.unique (
          lib.concatMap (
            srv:
            lib.optional (
              srv.url != null && srv.bearerTokenFile != null && builtins.elem typeName srv.enableFor
            ) srv.bearerTokenFile
          ) (lib.attrValues cfg.mcpServers)
        );
        sortedPaths = lib.sort (a: b: builtins.stringLength a > builtins.stringLength b) paths;
      in
      map (path: {
        inherit path;
        placeholder = mcpLib.tokenFilePlaceholder path;
      }) sortedPaths
    else
      [ ];

  hasTokenFileFor =
    typeName: t: fileName:
    tokenSpecsFor typeName t fileName != [ ];

  activationFor =
    typeName: t: fileName: file: target:
    let
      path = homePath target;
      specs = tokenSpecsFor typeName t fileName;
      hasSecrets = if specs != [ ] then "1" else "0";
      tokenMap =
        if specs == [ ] then
          ""
        else
          "${pkgs.writeText "${storeName "${typeName}-${fileName}"}-tokens.json" (builtins.toJSON specs)}";
      ops = pkgs.writeText "${storeName "${typeName}-${fileName}"}-ops.json" (
        builtins.toJSON (agentsLib.flatten file.onConflict (fileSettings typeName t fileName file target))
      );
    in
    if file.strategy == "merge" then
      ''${agentsMerge.${file.format}} ${path} ${lib.escapeShellArg "${ops}"} ${lib.escapeShellArg "${typeName} settings"} "$warnFile" ${hasSecrets} ${lib.escapeShellArg tokenMap}''
    else
      "${agentsOverwrite.${file.format}} ${path} ${lib.escapeShellArg "${generated typeName t fileName file target}"} ${hasSecrets} ${lib.escapeShellArg tokenMap}";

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

  mergeChecks = lib.filter (x: x != null) (
    perTarget (
      _: _: _: file: target:
      if file.strategy == "merge" then
        "${agentsMerge.${file.format}} --check ${homePath target}"
      else
        null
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
      target =
        if lib.hasPrefix "${builtins.storeDir}/" executable then
          executable
        else
          "${pkgs.writeShellScript "${storeName name}-exec" ''
            exec -- ${lib.escapeShellArg executable} "$@"
          ''}";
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
      makeWrapper ${lib.escapeShellArg target} "$out/bin/${name}" ${lib.escapeShellArgs args}
    '';

  # systemd unquotes the C-style escapes that JSON strings use and expands `%` specifiers.
  systemdEnvironment = lib.mapAttrsToList (
    name: value: lib.replaceStrings [ "%" ] [ "%%" ] (builtins.toJSON "${name}=${value}")
  );

  wrapperPackages = lib.concatLists (
    lib.mapAttrsToList (
      name: inst:
      let
        t = cfg.types.${inst.type};
      in
      lib.optional (inst.wrapper.enable && t.executable != null) (mkWrapper {
        inherit name;
        inherit (t) executable envVar;
        inherit (inst) dir env extraArgs;
        inherit (inst.wrapper) makeWrapperArgs;
      })
      ++ lib.concatLists (
        lib.mapAttrsToList (
          exeName: w:
          let
            exe = if w.executable != null then w.executable else t.executable;
          in
          lib.optional (exe != null) (mkWrapper {
            name = exeName;
            executable = exe;
            inherit (t) envVar;
            inherit (inst) dir env extraArgs;
            inherit (w) makeWrapperArgs;
          })
        ) inst.extraWrappers
      )
    ) knownInstances
  );

  validationAssertions = import ./validation.nix {
    inherit
      lib
      cfg
      sharingTypes
      knownInstances
      standaloneInstances
      configDirsOf
      instancesOf
      hasTokenFileFor
      declaresMcpKey
      ;
  };
in
{
  imports = [ ./options.nix ];

  config = lib.mkMerge [
    {
      _module.args.agentsLib = {
        inherit (agentsLib)
          force
          delete
          migrate
          union
          without
          ;
      };
    }
    (lib.mkIf cfg.enable {
      assertions = validationAssertions;

      warnings = lib.optionals (!pkgs.stdenv.hostPlatform.isLinux) (
        lib.mapAttrsToList (
          name: _:
          "programs.agents.mcpServers.${name}.service: services are created on Linux only; start the server yourself on this platform"
        ) (lib.filterAttrs (_: srv: srv.service != null) cfg.mcpServers)
      );

      home.packages =
        wrapperPackages
        ++ lib.filter (p: p != null) (lib.mapAttrsToList (_: t: t.package) cfg.types)
        ++ lib.mapAttrsToList (
          name: target: pkgs.writeShellScriptBin name ''exec -- ${lib.escapeShellArg target} "$@"''
        ) cfg.aliases;

      home.file = instructionFiles // linkedFiles;

      # An instance that left the shared directory still links its instructions there, which
      # checkLinkTargets would report as a collision with the instance's own instructions.
      home.activation.agentsInstructions = lib.hm.dag.entryBefore [ "checkLinkTargets" ] (
        lib.concatStrings (
          lib.concatLists (
            lib.mapAttrsToList (
              typeName: t:
              lib.mapAttrsToList (_: inst: ''
                if [ -L ${homePath "${inst.dir}/${t.instructionsFile}"} ] \
                  && [ "$(${readlink} ${homePath "${inst.dir}/${t.instructionsFile}"})" = ${homePath "${t.share.dir}/${t.instructionsFile}"} ]; then
                  if [[ -v DRY_RUN ]]; then
                    printf 'nix-agents: would remove link %s\n' ${homePath "${inst.dir}/${t.instructionsFile}"}
                  else
                    ${rm} -f ${homePath "${inst.dir}/${t.instructionsFile}"}
                  fi
                fi
              '') (unsharedInstancesOf typeName)
            ) cfg.types
          )
        )
      );

      home.activation.agentsDirs = lib.hm.dag.entryAfter [ "writeBoundary" ] (
        exportDryRun
        + lib.concatMapStringsSep "\n" (dir: "${agentsEnsure} directory ${homePath dir}") (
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
            exportDryRun
            + lib.concatStringsSep "\n" (
              map (f: "${agentsEnsure} file ${homePath "${cfg.common.dir}/${f}"}") cfg.common.ensureFiles
              ++ map (d: "${agentsEnsure} directory ${homePath "${cfg.common.dir}/${d}"}") cfg.common.directories
            )
          );

      home.activation.agentsShare =
        lib.hm.dag.entryAfter
          [
            "writeBoundary"
            "agentsDirs"
            "linkGeneration"
          ]
          (
            exportDryRun
            + lib.concatMapStringsSep "\n" (
              typeName:
              let
                t = shareStepTypes.${typeName};
                instructions = lib.optional (cfg.instructions != null) t.instructionsFile;
              in
              mkShare {
                reconcile = t.share.enable;
                sharedDir = t.share.dir;
                profileDirs = lib.mapAttrsToList (_: inst: inst.dir) (sharedInstancesOf typeName);
                unshareDirs = lib.mapAttrsToList (_: inst: inst.dir) (unsharedInstancesOf typeName);
                exclude = lib.unique (t.share.exclude ++ instanceScopedNames t);
                inherit (t.share) history keepFirst backupKeep;
                forceLinks = lib.unique (t.share.forceLinks ++ instructions ++ configScopedNames t);
                discard = lib.unique (t.share.discard ++ instructions);
              }
            ) (lib.attrNames shareStepTypes)
          );

      home.activation.agentsFiles =
        lib.hm.dag.entryAfter
          [
            "writeBoundary"
            "agentsDirs"
            "agentsShare"
          ]
          ''
            ${exportDryRun}
            parseFailures=0
            ${lib.concatMapStringsSep "\n" (
              check: "${check} || parseFailures=$((parseFailures + 1))"
            ) mergeChecks}
            if [ "$parseFailures" -gt 0 ]; then
              printf 'ERROR: nix-agents: could not parse %s managed file(s); no managed file was written\n' "$parseFailures" >&2
              exit 1
            fi

            warnFile=${homePath cfg.warningsFile}
            if [[ ! -v DRY_RUN ]]; then
              ${mkdir} -p "$(${dirname} "$warnFile")"
              ${rm} -f "$warnFile"
            fi
            ${lib.concatStringsSep "\n" activeFiles}
            if [[ ! -v DRY_RUN ]] && [ -s "$warnFile" ]; then
              summary=$(printf 'WARN: nix-agents: %s settings conflict(s) kept the existing value; see %s' "$(${wc} -l < "$warnFile")" "$warnFile")
              if [ -t 2 ]; then
                printf '\033[1;33m%s\033[0m\n' "$summary" >&2
              else
                printf '%s\n' "$summary" >&2
              fi
            fi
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
              RestartSec = "2s";
            }
            // lib.optionalAttrs (srv.service.environment != { }) {
              Environment = systemdEnvironment srv.service.environment;
            };
            Install.WantedBy = [ "default.target" ];
          }
        ) (lib.filterAttrs (_: srv: srv.service != null) cfg.mcpServers)
      );
    })
  ];
}
