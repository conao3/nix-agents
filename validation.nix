{
  lib,
  cfg,
  sharingTypes,
  knownInstances,
}:
let
  validName = name: builtins.match "[A-Za-z0-9_][A-Za-z0-9_.+-]*" name != null;
  validEnvName = name: builtins.match "[A-Za-z_][A-Za-z0-9_]*" name != null;
  validHomePath =
    path: lib.all (part: part != "" && part != "." && part != "..") (lib.splitString "/" path);

  entry = name: value: { inherit name value; };
  pathEntries = option: lib.imap0 (i: entry "${option}[${toString i}]");

  managedDirs = [
    (entry "common.dir" cfg.common.dir)
  ]
  ++ lib.mapAttrsToList (name: inst: entry "instances.${name}.dir" inst.dir) cfg.instances
  ++ lib.mapAttrsToList (name: t: entry "types.${name}.share.dir" t.share.dir) sharingTypes;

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
        lib.optional (t.homeDir != null) (entry "types.${name}.homeDir" t.homeDir)
        ++ [ (entry "types.${name}.instructionsFile" t.instructionsFile) ]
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
        }; each instance, common directory, and enabled shared directory must be separate";
      }
      ++ directoryAssertions rest;
in
map (path: {
  assertion = validHomePath path.value;
  message = "programs.agents.${path.name}: use a non-empty relative path without empty, '.' or '..' components";
}) homePaths
++ directoryAssertions managedDirs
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
  lib.mapAttrsToList (name: inst: [
    {
      assertion = lib.all validEnvName (lib.attrNames inst.env);
      message = "programs.agents.instances.${name}.env: keys must be valid shell environment variable names";
    }
    {
      assertion = !(inst.env ? ${cfg.types.${inst.type}.envVar});
      message = "programs.agents.instances.${name}.env: do not override the type's configuration-directory variable";
    }
  ]) knownInstances
)
++ lib.concatLists (
  lib.mapAttrsToList (
    name: t:
    lib.optionals (t.mcp != null) (
      map (file: {
        assertion = t.files ? ${file};
        message = "programs.agents.types.${name}.mcp.files: '${file}' is not declared in the type's files";
      }) t.mcp.files
    )
  ) cfg.types
)
