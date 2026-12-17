open Mcp_kit
open Yojson.Safe.Util

let content schema = `Assoc [ ("application/json", `Assoc [ ("schema", schema) ]) ]
let response description = `Assoc [ ("description", `String description) ]

let path (scope, tool) =
  let spec = Tool.to_yojson tool in
  let input = member "inputSchema" spec and output = member "outputSchema" spec in
  let ok = `Assoc [ ("description", `String "Success"); ("content", content output) ] in
  let post =
    `Assoc
      [
        ("x-scope", `String scope);
        ("security", `List [ `Assoc [ ("bearer", `List []) ] ]);
        ("operationId", `String (Tool.name tool));
        ("summary", member "description" spec);
        ("requestBody", `Assoc [ ("required", `Bool true); ("content", content input) ]);
        ( "responses",
          `Assoc
            [
              ("200", ok);
              ("401", response "Unauthorized");
              ("403", response "Forbidden");
              ("404", response "Missing");
              ("502", response "RPC error");
              ("400", response "Malformed JSON");
              ("422", response "Invalid arguments");
              ("500", response "Contract failure");
            ] );
      ]
  in
  ("/" ^ Tool.name tool, `Assoc [ ("post", post) ])

let openapi tools =
  `Assoc
    [
      ("openapi", `String "3.1.0");
      ("info", `Assoc [ ("title", `String "Universal Functions"); ("version", `String "0.1.0") ]);
      ( "components",
        `Assoc
          [
            ( "securitySchemes",
              `Assoc
                [ ("bearer", `Assoc [ ("type", `String "http"); ("scheme", `String "bearer") ]) ] );
          ] );
      ("paths", `Assoc (List.map path tools));
    ]
  |> Yojson.Safe.to_string

let docs =
  {|<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Universal Functions</title>
<style>body{font:18px/1.5 system-ui;margin:7vh auto;padding:0 5%;max-width:720px;color:#162844}small,a{color:#066960}input,button,pre{font:16px monospace;padding:12px;border-radius:6px;border:1px solid #acbaba}label{display:grid;margin:12px 0}button{background:#066960;color:white;cursor:pointer}pre{background:#eef6f5;white-space:pre-wrap}section{margin:40px 0}</style>
<small>OCAML &nbsp; / &nbsp; MCP &nbsp; / &nbsp; HTTP</small>
<h1>Universal Functions</h1><label>Bearer token<input type=password id=token autocomplete=off></label><button id=load>Load functions</button> <a hidden>OpenAPI 3.1 ↗</a>
<main></main><script>
function add(parent,tag,text){const el=document.createElement(tag);el.textContent=text;parent.append(el);return el}
const token=document.querySelector('#token'),load=document.querySelector('#load');
const main=document.querySelector('main'),link=document.querySelector('a');
function clear(){main.replaceChildren();if(!link.hidden)URL.revokeObjectURL(link.href);link.hidden=true}
token.oninput=clear;
/*offline*/
load.onclick=async()=>{
const headers={Authorization:'Bearer '+document.querySelector('#token').value.trim()};
clear();
let api=window.spec;
if(!api){const r=await fetch('/openapi.json',{headers});if(!r.ok){main.textContent='Access unavailable';return}
api=await r.json()}if(headers.Authorization!=='Bearer '+token.value.trim())return;link.hidden=false;link.href=URL.createObjectURL(new Blob([JSON.stringify(api,null,2)],{type:'application/json'}));
if(!Object.keys(api.paths).length)main.textContent='No granted functions';
for(const [path,{post}] of Object.entries(api.paths)){
const section=add(document.querySelector('main'),'section','');
add(section,'h2','POST '+path);add(section,'p',post.summary+' · '+post['x-scope']);
const form=add(section,'form','');
const schema=post.requestBody.content['application/json'].schema;
for(const [name,field] of Object.entries(schema.properties)){
const input=add(add(form,'label',name+' · '+field.type),'input','');
input.name=name;input.required=true;input.type=field.type==='integer'?'number':'text'}
if(!window.spec)add(form,'button','Run function');else form.remove();
const out=add(section,'pre','Returns '+Object.keys(post.responses[200].content['application/json'].schema.properties).join(', '));
form.onsubmit=async e=>{e.preventDefault();const data={};
for(const i of form.querySelectorAll('input'))data[i.name]=i.type==='number'?i.valueAsNumber:i.value;
const r=await fetch(path,{method:'POST',headers:{...headers,'Content-Type':'application/json'},body:JSON.stringify(data)});
out.textContent=r.status+'\n'+JSON.stringify(await r.json(),null,2)}
}};if(window.spec){token.parentNode.hidden=true;token.parentNode.style.display='none';load.hidden=true;load.click()}
</script></html>|}
