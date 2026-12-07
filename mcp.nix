{ lib }:
let
  shellWord = s: if builtins.match "[A-Za-z0-9_./~-]+" s != null then s else lib.escapeShellArg s;

  tokenFilePlaceholder = path: "__NIX_AGENTS_BEARER_TOKEN_FILE__:${path}__";

  bearerHeaders =
    {
      envFormat ? var: "\${${var}}",
      allowTokenFile ? false,
    }:
    srv:
    if allowTokenFile && srv.bearerTokenFile != null then
      { Authorization = "Bearer ${tokenFilePlaceholder srv.bearerTokenFile}"; }
    else if srv.bearerTokenEnvVar != null then
      { Authorization = "Bearer ${envFormat srv.bearerTokenEnvVar}"; }
    else
      { };

  allHeaders = opts: srv: srv.headers // bearerHeaders opts srv;

  stdio =
    srv:
    {
      inherit (srv) command args;
    }
    // lib.optionalAttrs (srv.env != { }) { inherit (srv) env; };

  renderers = {
    claude =
      _: srv:
      let
        headers = allHeaders { } srv;
      in
      if srv.url != null then
        {
          type = "http";
          inherit (srv) url;
        }
        // lib.optionalAttrs (headers != { }) { inherit headers; }
        // lib.optionalAttrs (srv.bearerTokenFile != null) {
          headersHelper = "printf '{\"Authorization\":\"Bearer %s\"}' \"$(tr -d ' \\t\\r\\n' < ${shellWord srv.bearerTokenFile})\"";
        }
      else
        { type = "stdio"; } // stdio srv;

    codex =
      _: srv:
      let
        httpHeaders =
          srv.headers
          // lib.optionalAttrs (srv.bearerTokenFile != null) {
            Authorization = "Bearer ${tokenFilePlaceholder srv.bearerTokenFile}";
          };
      in
      if srv.url != null then
        {
          inherit (srv) url;
        }
        // lib.optionalAttrs (srv.bearerTokenFile == null && srv.bearerTokenEnvVar != null) {
          bearer_token_env_var = srv.bearerTokenEnvVar;
        }
        // lib.optionalAttrs (httpHeaders != { }) { http_headers = httpHeaders; }
      else
        stdio srv;

    cursor =
      _: srv:
      let
        headers = allHeaders { allowTokenFile = true; } srv;
      in
      if srv.url != null then
        { inherit (srv) url; } // lib.optionalAttrs (headers != { }) { inherit headers; }
      else
        { type = "stdio"; } // stdio srv;

    opencode =
      _: srv:
      let
        headers = allHeaders {
          envFormat = var: "{env:${var}}";
          allowTokenFile = true;
        } srv;
      in
      if srv.url != null then
        {
          type = "remote";
          inherit (srv) url;
          oauth = false;
        }
        // lib.optionalAttrs (headers != { }) { inherit headers; }
      else
        {
          type = "local";
          command = [ srv.command ] ++ srv.args;
        }
        // lib.optionalAttrs (srv.env != { }) { environment = srv.env; };

    devin =
      _: srv:
      let
        headers = allHeaders { allowTokenFile = true; } srv;
      in
      if srv.url != null then
        {
          transport = "http";
          inherit (srv) url;
        }
        // lib.optionalAttrs (headers != { }) { inherit headers; }
      else
        { transport = "stdio"; } // stdio srv;

    agy =
      _: srv:
      let
        headers = allHeaders { allowTokenFile = true; } srv;
      in
      if srv.url != null then
        {
          disabled = false;
          serverUrl = srv.url;
        }
        // lib.optionalAttrs (headers != { }) { inherit headers; }
      else
        { disabled = false; } // stdio srv;
  };
in
{
  render =
    { format, typeName }:
    servers:
    lib.mapAttrs renderers.${format} (
      lib.filterAttrs (_: srv: builtins.elem typeName srv.enableFor) servers
    );
}
