open Common

let path = ".uf/desktop.mcpb"
let entry = "server/index.cjs"

let setting title description extras =
  `Assoc
    ([
       ("type", `String "string");
       ("title", `String title);
       ("description", `String description);
       ("required", `Bool true);
     ]
    @ extras)

let settings =
  `Assoc
    [
      ("port", setting "UF port" "Loopback port used by uf serve." [ ("default", `String "8787") ]);
      ( "token",
        setting "Access token" "Paste a scoped UF bearer token without the Bearer prefix."
          [ ("sensitive", `Bool true) ] );
    ]

let manifest ~proxy name =
  let config =
    [ ("command", `String "node"); ("args", `List [ `String ("${__dirname}/" ^ entry) ]) ]
  in
  let env =
    `Assoc
      [ ("UF_PORT", `String "${user_config.port}"); ("UF_TOKEN", `String "${user_config.token}") ]
  in
  let config = if proxy then ("env", env) :: config else config in
  let server =
    `Assoc
      [ ("type", `String "node"); ("entry_point", `String entry); ("mcp_config", `Assoc config) ]
  in
  let description =
    if proxy then "Connect to the authorized tools of a local UF server."
    else "Local MCP server packaged with UF."
  in
  `Assoc
    ([
       ("manifest_version", `String "0.3");
       ("name", `String name);
       ("version", `String "1.0.0");
       ("description", `String description);
       ("author", `Assoc [ ("name", `String name) ]);
       ("server", server);
       ("tools_generated", `Bool true);
     ]
    @ if proxy then [ ("user_config", settings) ] else [])

let archive ~proxy name code =
  if not (Sys.file_exists ".uf") then Unix.mkdir ".uf" 0o700;
  let temp = Filename.temp_file ~temp_dir:".uf" "desktop-" ".tmp" in
  Fun.protect
    ~finally:(fun () -> if Sys.file_exists temp then Sys.remove temp)
    (fun () ->
      let zip = Zip.open_out temp in
      Fun.protect
        ~finally:(fun () -> Zip.close_out zip)
        (fun () ->
          let add file data = Zip.add_entry data zip ~mtime:946684800. file in
          add "manifest.json" (Json.pretty_to_string (manifest ~proxy name));
          add entry code);
      Sys.rename temp path)

let build () =
  let dir = Filename.basename (Sys.getcwd ()) in
  let slug = Str.global_replace (Str.regexp "[^a-z0-9]+") "-" (String.lowercase_ascii dir) in
  let slug = String.sub slug 0 (min 40 (String.length slug)) in
  let slug = Str.replace_first (Str.regexp "-$") "" slug in
  let name = if slug = "" then "uf-local" else "uf-" ^ slug in
  archive ~proxy:true name (read (runtime / "desktop.cjs"))

let standalone file name =
  if (not (matches "[a-z0-9][a-z0-9-]*" name)) || String.length name > 64 then
    failwith "Use a lowercase bundle name with digits or hyphens";
  archive ~proxy:false name (read file);
  print_endline path
