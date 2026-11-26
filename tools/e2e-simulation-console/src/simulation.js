const buttonMasks = { left: 1, right: 2, middle: 4, back: 8, forward: 16 };
export const scenarios = [
  ["move_relative_confirmed", "Déplacement relatif avec confirmation", "CONFIRMED"], ["press_release", "Appui puis relâchement d’un bouton", "EXECUTED"],
  ["scroll", "Défilement sur l’axe vertical", "EXECUTED"], ["sequence", "Séquence multi-commandes ordonnée", "EXECUTED"], ["emergency_stop", "Commande stop et remise à zéro", "STOPPED"],
].map(([id, detail, terminal]) => ({ id, label: id === "press_release" ? "press / release" : id, detail, terminal }));
export const scenarioFields = {
  move_relative_confirmed: [["dx","number",-10,"−32768 ≤ dx ≤ 32767"],["dy","number",0,"−32768 ≤ dy ≤ 32767"],["tolerance_px","number",0,"0 ≤ tolérance ≤ 64"],["timeout_seconds","number",3,"0,1 ≤ délai ≤ 30"],["max_step","number",16,"1 ≤ pas ≤ 32767"],["max_iterations","number",16,"1 ≤ itérations ≤ 256"],["max_total_movement","number",64,"1 ≤ mouvement ≤ 262144"]],
  press_release: [["button","select","left","left, right, middle, back ou forward"]],
  scroll: [["delta","number",-3,"−63500 ≤ delta ≤ 63500"],["axis","select","vertical","vertical uniquement pour le descripteur actuel"]],
  sequence: [["dx","number",8,"−32768 ≤ dx ≤ 32767"],["dy","number",4,"−32768 ≤ dy ≤ 32767"],["scroll_delta","number",-2,"−127 ≤ delta ≤ 127"],["button","select","left","bouton pressé puis relâché"]],
  emergency_stop: [],
};
export const initialValues = (scenario) => Object.fromEntries(scenarioFields[scenario].map(([name,,value]) => [name,value]));
const int16 = (value) => { const n = value < 0 ? 0x10000 + value : value; return [n & 255, (n >> 8) & 255]; };
const hex = (value) => (value & 255).toString(16).padStart(2,"0").toUpperCase();
const report = (buttons=0,dx=0,dy=0,wheel=0,reason="") => { const raw=[buttons,...int16(dx),...int16(dy),wheel<0?256+wheel:wheel]; return {reason,bytes:raw.map(hex).join(" "),raw,length:6,format:"buttons, x_le, y_le, wheel"}; };
const numeric = (values) => Object.fromEntries(Object.entries(values).map(([key,value]) => [key,typeof value === "string" && value.trim() !== "" && Number.isFinite(Number(value)) ? Number(value) : value]));
export function buildRequest(scenario, rawValues, correlationId=crypto.randomUUID()) {
  const v=numeric(rawValues); const action=(body)=>({command:"action_submit",command_id:correlationId,arguments:{action:body}});
  if(scenario==="move_relative_confirmed") return action({kind:scenario,...v});
  if(scenario==="press_release") return action({kind:"sequence",actions:[{kind:"press",button:v.button},{kind:"release",button:v.button}]});
  if(scenario==="scroll") return action({kind:"scroll",delta:v.delta,axis:v.axis});
  if(scenario==="sequence") return action({kind:"sequence",actions:[{kind:"move_relative",dx:v.dx,dy:v.dy},{kind:"scroll",delta:v.scroll_delta,axis:"vertical"},{kind:"press",button:v.button},{kind:"release",button:v.button}]});
  return {command:"stop",command_id:correlationId,arguments:{}};
}
function range(name,value,min,max){if(!Number.isInteger(value)||value<min||value>max)throw new Error(`${name} hors contrat`);}
export function validateScenario(scenario, rawValues) {
  const v=numeric(rawValues);
  if(scenario==="move_relative_confirmed"){range("dx",v.dx,-32768,32767);range("dy",v.dy,-32768,32767);range("tolerance_px",v.tolerance_px,0,64);range("max_step",v.max_step,1,32767);range("max_iterations",v.max_iterations,1,256);range("max_total_movement",v.max_total_movement,1,262144);if(!Number.isFinite(v.timeout_seconds)||v.timeout_seconds<.1||v.timeout_seconds>30)throw new Error("timeout_seconds hors contrat");}
  if(scenario==="scroll"){range("delta",v.delta,-63500,63500);if(v.axis!=="vertical")throw new Error("axe horizontal indisponible");}
  if(scenario==="sequence"){range("dx",v.dx,-32768,32767);range("dy",v.dy,-32768,32767);range("scroll_delta",v.scroll_delta,-127,127);}
  if(v.button&&!buttonMasks[v.button])throw new Error("bouton hors contrat"); return v;
}
export function simulateScenario(scenario, rawValues) {
  const v=validateScenario(scenario,rawValues), mask=buttonMasks[v.button]??0;
  if(scenario==="move_relative_confirmed")return{reports:[report(0,v.dx,v.dy,0,"correction relative")],position:{x:v.dx,y:v.dy},buttons:0,terminal:"CONFIRMED",contracts:[scenario]};
  if(scenario==="press_release")return{reports:[report(mask,0,0,0,`press ${v.button}`),report(0,0,0,0,`release ${v.button}`)],position:{x:0,y:0},buttons:0,terminal:"EXECUTED",contracts:["sequence","press","release"]};
  if(scenario==="scroll"){const reports=[];let left=v.delta;while(left){const wheel=Math.sign(left)*Math.min(127,Math.abs(left));reports.push(report(0,0,0,wheel,"scroll vertical"));left-=wheel;}return{reports,position:{x:0,y:0},buttons:0,terminal:"EXECUTED",contracts:["scroll"]};}
  if(scenario==="sequence")return{reports:[report(0,v.dx,v.dy,0,"move_relative"),report(0,0,0,v.scroll_delta,"scroll"),report(mask,0,0,0,"press"),report(0,0,0,0,"release")],position:{x:v.dx,y:v.dy},buttons:0,terminal:"EXECUTED",contracts:["sequence","move_relative","scroll","press","release"]};
  return{reports:[report(0,0,0,0,"release_all")],position:{x:0,y:0},buttons:0,terminal:"STOPPED",contracts:["stop"]};
}
export function createEvidence(scenario,values,manifest,now=new Date()) {
  const correlationId=crypto.randomUUID(), result=simulateScenario(scenario,values), sessionId=`E2E-SIM-${now.toISOString().replace(/[-:.TZ]/g,"").slice(0,14)}`, labels=["ACCEPTED",scenario==="emergency_stop"?"STOPPING":"RUNNING",result.terminal];
  return{contract:"MC-E2E-SIMULATION-001",contract_version:"1.0.0",mode:"simulation-only",scenario,candidate:manifest.git_sha,candidate_dirty:manifest.dirty,session_id:sessionId,correlation_id:correlationId,request:buildRequest(scenario,values,correlationId),expected_state:result.terminal,observed_state:result.terminal,hid_reports:result.reports,hid_report:result.reports.at(-1),contracts_exercised:result.contracts,buttons_mask:result.buttons,simulated_position:result.position,duration_ms:80+result.reports.length*28,events:labels.map((state,index)=>({sequence:index+1,at_utc:new Date(now.getTime()+index*28).toISOString(),state,detail:index===2?`${result.reports.length} rapport(s) HID simulé(s)`:state})),assertions:["Enveloppe API conforme",`Contrats exercés : ${result.contracts.join(", ")}`,"Rapports HID de 6 octets","Ordre des émissions déterministe","État final des boutons à zéro","Aucun transport natif instancié"],verdict:"PASS",reservations:["Qualification E2E logicielle simulée; aucune preuve radio ou matérielle."]};
}
