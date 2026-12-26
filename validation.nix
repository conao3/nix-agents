{
  lib,
  cfg,
  sharingTypes,
  knownInstances,
  standaloneInstances,
  configDirsOf,
  instancesOf,
  hasTokenFileFor,
  declaresMcpKey,
}:
let
  validName = name: builtins.match "[A-Za-z0-9_][A-Za-z0-9_.+-]*" name != null;
  validEnvName = name: builtins.match "[A-Za-z_][A-Za-z0-9_]*" name != null;
  validHomePath =
    path: lib.all (part: part != "" && part != "." && part != "..") (lib.splitString "/" path);

  overridesEnvVar =
    envVar:
    let
      go =
        args:
        if args == [ ] then
          false
        else
          let
            flag = builtins.head args;
            rest = builtins.tail args;
          in
          if
            builtins.elem flag [
              "--set"
              "--set-default"
            ]
          then
            (rest != [ ] && builtins.head rest == envVar) || go (lib.drop 2 rest)
          else if flag == "--unset" then
            (rest != [ ] && builtins.head rest == envVar) || go (lib.drop 1 rest)
          else if
            builtins.elem flag [
              "--argv0"
              "--chdir"
              "--run"
              "--add-flags"
              "--append-flags"
              "--add-flag"
              "--append-flag"
            ]
          then
            go (lib.drop 1 rest)
          else if
            builtins.elem flag [
              "--prefix"
              "--suffix"
              "--prefix-each"
              "--suffix-each"
              "--prefix-contents"
              "--suffix-contents"
            ]
          then
            go (lib.drop 3 rest)
          else
            go rest;
    in
    go;

  entry = name: value: { inherit name value; };
  pathEntries = option: lib.imap0 (i: entry "${option}[${toString i}]");

  managedDirs = [
    (entry "common.dir" cfg.common.dir)
  ]
  ++ lib.mapAttrsToList (name: inst: entry "instances.${name}.dir" inst.dir) cfg.instances
  ++ lib.mapAttrsToList (name: t: entry "types.${name}.share.dir" t.share.dir) sharingTypes
  ++ lib.concatLists (
    lib.mapAttrsToList (
      name: t: lib.optional (t.homeDir != null) (entry "types.${name}.homeDir" t.homeDir)
    ) cfg.types
  );

  homePaths =
    managedDirs
    ++ [
      (entry "baseDir" cfg.baseDir)
      (entry "warningsFile" cfg.warningsFile)
      (entry "common.instructionsFile" cfg.common.instructionsFile)
    ]
    ++ pathEntries "common.directories" cfg.common.directories
    ++ pathEntries "common.ensureFiles" cfg.common.ensureFiles
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: t:
        [ (entry "types.${name}.instructionsFile" t.instructionsFile) ]
        ++ lib.optionals t.share.enable (
          pathEntries "types.${name}.share.forceLinks" t.share.forceLinks
          ++ [ (entry "types.${name}.share.history.file" t.share.history.file) ]
        )
        ++ lib.concatLists (
          lib.mapAttrsToList (
            file: opts:
            [ (entry "types.${name}.files.${file} (name)" file) ]
            ++ pathEntries "types.${name}.files.${file}.extraTargets" opts.extraTargets
          ) t.files
        )
      ) cfg.types
    );

  wrappersByName = lib.groupBy (wrapper: wrapper.name) (
    lib.concatLists (
      lib.mapAttrsToList (
        name: inst:
        lib.optional inst.wrapper.enable (entry name "instances.${name}.wrapper")
        ++ lib.mapAttrsToList (exe: _: entry exe "instances.${name}.extraWrappers.${exe}") (
          inst.extraWrappers
        )
      ) cfg.instances
    )
    ++ lib.mapAttrsToList (name: _: entry name "aliases.${name}") cfg.aliases
  );

  allTargets =
    lib.optionals (cfg.instructions != null) (
      [
        {
          target = "${cfg.common.dir}/${cfg.common.instructionsFile}";
          source = "instructions (common)";
        }
      ]
      ++ lib.mapAttrsToList (typeName: t: {
        target = "${t.share.dir}/${t.instructionsFile}";
        source = "types.${typeName}.instructionsFile (shared)";
      }) sharingTypes
    )
    ++
      lib.mapAttrsToList
        (instName: inst: {
          target = "${inst.dir}/${cfg.types.${inst.type}.instructionsFile}";
          source = "instances.${instName}.instructions";
        })
        (
          lib.filterAttrs (_: inst: inst.instructions != null || cfg.instructions != null) standaloneInstances
        )
    ++ lib.concatLists (
      lib.mapAttrsToList (
        typeName: t:
        lib.concatLists (
          lib.mapAttrsToList (
            fileName: file:
            let
              dirs =
                if file.scope == "config" then
                  configDirsOf t
                else
                  lib.mapAttrsToList (_: inst: inst.dir) (instancesOf typeName);
            in
            map (dir: {
              target = "${dir}/${fileName}";
              source = "types.${typeName}.files.${fileName} (${dir})";
            }) dirs
            ++ lib.imap0 (i: target: {
              inherit target;
              source = "types.${typeName}.files.${fileName}.extraTargets[${toString i}]";
            }) file.extraTargets
          ) t.files
        )
      ) cfg.types
    );

  targetsByPath = lib.groupBy (e: e.target) allTargets;

  # Activation deletes the previous warningsFile, also through an instance's link into
  # the shared directory, so it must not be a file that holds anything else.
  warningsFileConflicts = lib.filter (e: e.target == cfg.warningsFile) (
    allTargets
    ++ map (file: {
      target = "${cfg.common.dir}/${file}";
      source = "common.ensureFiles";
    }) cfg.common.ensureFiles
    ++ lib.concatLists (
      lib.mapAttrsToList (
        typeName: t:
        let
          sharedInstances = lib.filterAttrs (_: inst: inst.share) (instancesOf typeName);
          files =
            lib.optional (cfg.instructions != null) t.instructionsFile
            ++ lib.attrNames (lib.filterAttrs (_: file: file.scope == "config") t.files)
            ++ [ t.share.history.file ];
        in
        lib.concatMap (
          dir:
          map (file: {
            target = "${dir}/${file}";
            source = "types.${typeName} (${dir})";
          }) files
        ) ([ t.share.dir ] ++ lib.mapAttrsToList (_: inst: inst.dir) sharedInstances)
      ) sharingTypes
    )
  );

  directoryAssertions =
    dirs:
    if dirs == [ ] then
      [ ]
    else
      let
        dir = builtins.head dirs;
        rest = builtins.tail dirs;
        overlaps =
          other:
          dir.value == other.value
          || lib.hasPrefix "${dir.value}/" other.value
          || lib.hasPrefix "${other.value}/" dir.value;
        conflicts = lib.filter overlaps rest;
      in
      lib.optional (conflicts != [ ]) {
        assertion = false;
        message = "programs.agents.${dir.name} overlaps with ${
          lib.concatMapStringsSep ", " (other: other.name) conflicts
        }; each instance, common directory, homeDir, and enabled shared directory must be separate";
      }
      ++ directoryAssertions rest;
in
map (path: {
  assertion = validHomePath path.value;
  message = "programs.agents.${path.name}: use a non-empty relative path without empty, '.' or '..' components";
}) homePaths
++ directoryAssertions managedDirs
++ lib.mapAttrsToList (target: entries: {
  assertion = builtins.length entries == 1;
  message = "programs.agents: duplicate target path '${target}' in ${
    lib.concatMapStringsSep ", " (e: e.source) entries
  }";
}) targetsByPath
++ [
  {
    assertion = warningsFileConflicts == [ ];
    message = "programs.agents.warningsFile: '${cfg.warningsFile}' is also used by ${
      lib.concatStringsSep ", " (lib.unique (map (e: e.source) warningsFileConflicts))
    }; use a separate path";
  }
]
++ lib.concatLists (
  lib.mapAttrsToList (name: entries: [
    {
      assertion = validName name;
      message = "programs.agents: invalid executable name '${name}' in ${(builtins.head entries).value}";
    }
    {
      assertion = builtins.length entries == 1;
      message = "programs.agents: duplicate executable name '${name}' in ${
        lib.concatMapStringsSep ", " (wrapper: wrapper.value) entries
      }";
    }
  ]) wrappersByName
)
++ lib.mapAttrsToList (name: target: {
  assertion = name != target;
  message = "programs.agents.aliases.${name}: alias cannot target itself";
}) cfg.aliases
++ lib.mapAttrsToList (name: _: {
  assertion = validName name;
  message = "programs.agents.zshFunctions.${name}: invalid function name";
}) cfg.zshFunctions
++ lib.concatLists (
  lib.mapAttrsToList (
    name: t:
    [
      {
        assertion = validName name && t.envVar != "";
        message = "programs.agents.types.${name}: invalid type name";
      }
      {
        assertion = t.executable != null;
        message = "programs.agents.types.${name}.executable: must be set when package is null";
      }
    ]
    ++ lib.optionals (t.mcp != null) (
      [
        {
          assertion = t.mcp.key != "";
          message = "programs.agents.types.${name}.mcp.key: must not be empty";
        }
      ]
      ++ map (file: {
        assertion = t.files ? ${file};
        message = "programs.agents.types.${name}.mcp.files: '${file}' is not declared in the type's files";
      }) t.mcp.files
    )
    ++ lib.concatLists (
      lib.mapAttrsToList (fileName: file: [
        {
          assertion = !(file.strategy == "link" && hasTokenFileFor name t fileName);
          message = "programs.agents.types.${name}.files.${fileName}: bearerTokenFile cannot be resolved with strategy = \"link\"; use \"merge\" or \"overwrite\"";
        }
        {
          assertion = file.source == null || file.strategy != "merge";
          message = "programs.agents.types.${name}.files.${fileName}: source cannot be merged";
        }
        {
          assertion = file.source == null || (!lib.isFunction file.settings && file.settings == { });
          message = "programs.agents.types.${name}.files.${fileName}: source cannot be combined with settings";
        }
        {
          assertion = file.source == null || !(t.mcp != null && builtins.elem fileName t.mcp.files);
          message = "programs.agents.types.${name}.files.${fileName}: source cannot be used for a file listed in mcp.files";
        }
        {
          assertion = !(declaresMcpKey name t fileName file);
          message = "programs.agents.types.${name}.files.${fileName}.settings: do not set the mcp.key '${t.mcp.key}'; declare the servers in programs.agents.mcpServers";
        }
      ]) t.files
    )
  ) cfg.types
)
++ lib.concatLists (
  lib.mapAttrsToList (name: inst: [
    {
      assertion = validName name && lib.all (part: part != "") (lib.splitString "." name);
      message = "programs.agents.instances.${name}: invalid instance name (dots must separate non-empty components)";
    }
    {
      assertion = cfg.types ? ${inst.type};
      message = "programs.agents.instances.${name}: unknown type '${inst.type}'";
    }
  ]) cfg.instances
)
++ lib.concatLists (
  lib.mapAttrsToList (
    name: inst:
    let
      t = cfg.types.${inst.type};
    in
    [
      {
        assertion = lib.all validEnvName (lib.attrNames inst.env);
        message = "programs.agents.instances.${name}.env: keys must be valid shell environment variable names";
      }
      {
        assertion = !(inst.env ? ${t.envVar});
        message = "programs.agents.instances.${name}.env: do not override the type's configuration-directory variable";
      }
      {
        assertion = !(t.share.enable && inst.share) || inst.instructions == null;
        message = "programs.agents.instances.${name}: instructions of a shared instance come from programs.agents.instructions";
      }
      {
        assertion = !(overridesEnvVar t.envVar inst.wrapper.makeWrapperArgs);
        message = "programs.agents.instances.${name}.wrapper.makeWrapperArgs: do not override the type's configuration-directory variable '${t.envVar}'";
      }
    ]
    ++ lib.mapAttrsToList (exe: w: {
      assertion = !(overridesEnvVar t.envVar w.makeWrapperArgs);
      message = "programs.agents.instances.${name}.extraWrappers.${exe}.makeWrapperArgs: do not override the type's configuration-directory variable '${t.envVar}'";
    }) inst.extraWrappers
  ) knownInstances
)
++ lib.concatLists (
  lib.mapAttrsToList (
    name: srv:
    [
      {
        assertion = (srv.url == null) != (srv.command == null);
        message = "programs.agents.mcpServers.${name}: set exactly one of url and command";
      }
      {
        assertion =
          !(srv.bearerTokenEnvVar != null && srv.bearerTokenFile != null)
          && (srv.bearerTokenEnvVar == null || validEnvName srv.bearerTokenEnvVar)
          && (srv.bearerTokenFile == null || srv.bearerTokenFile != "");
        message = "programs.agents.mcpServers.${name}: set at most one of bearerTokenEnvVar and bearerTokenFile";
      }
      {
        assertion =
          srv.command == null
          || (
            srv.headers == { }
            && srv.bearerTokenEnvVar == null
            && srv.bearerTokenFile == null
            && srv.service == null
          );
        message = "programs.agents.mcpServers.${name}: headers, bearerTokenEnvVar, bearerTokenFile, and service require url (HTTP server), not command";
      }
      {
        assertion =
          (srv.bearerTokenEnvVar == null && srv.bearerTokenFile == null)
          || !(lib.any (header: lib.toLower header == "authorization") (lib.attrNames srv.headers));
        message = "programs.agents.mcpServers.${name}: headers.Authorization cannot be combined with bearerTokenEnvVar or bearerTokenFile";
      }
      {
        assertion = srv.url == null || (srv.args == [ ] && srv.env == { });
        message = "programs.agents.mcpServers.${name}: args and env require command (stdio server), not url";
      }
      {
        assertion = lib.all validEnvName (lib.attrNames srv.env);
        message = "programs.agents.mcpServers.${name}.env: keys must be valid shell environment variable names";
      }
      {
        assertion = srv.service == null || lib.all validEnvName (lib.attrNames srv.service.environment);
        message = "programs.agents.mcpServers.${name}.service.environment: keys must be valid shell environment variable names";
      }
      {
        assertion = srv.service == null || validName name;
        message = "programs.agents.mcpServers.${name}: server name must be a valid systemd unit identifier when service is set";
      }
    ]
    ++ map (typeName: {
      assertion = cfg.types ? ${typeName} && cfg.types.${typeName}.mcp != null;
      message = "programs.agents.mcpServers.${name}.enableFor: type '${typeName}' has no mcp output";
    }) srv.enableFor
  ) cfg.mcpServers
)
