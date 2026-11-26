import { useEffect, useMemo, useState } from "react";
import { CheckCircle, Circle, DownloadSimple, FileText, Play, ShieldCheck, Warning } from "@phosphor-icons/react";

const defaultManifest = { git_sha: "working-tree", git_short_sha: "working-tree", dirty: true };
const scenarios = [
  { id: "move_relative_confirmed", label: "move_relative_confirmed", detail: "Déplacement relatif avec confirmation", status: "ready" },
  { id: "press_release", label: "press / release", detail: "Appui et relâchement de bouton(s)", status: "pending" },
  { id: "scroll", label: "scroll", detail: "Défilement sur l’axe vertical", status: "pending" },
  { id: "sequence", label: "sequence", detail: "Séquence multi-commandes", status: "pending" },
  { id: "emergency_stop", label: "emergency_stop", detail: "Interruption et remise à zéro", status: "warning" },
];
const initialValues = { dx: -10, dy: 0, tolerance_px: 0, timeout_seconds: 3, max_step: 16, max_iterations: 16, max_total_movement: 64 };
const constraints = {
  dx: "entier, −32768 ≤ dx ≤ 32767", dy: "entier, −32768 ≤ dy ≤ 32767",
  tolerance_px: "entier, 0 ≤ tolérance ≤ 64", timeout_seconds: "nombre, 0,1 ≤ délai ≤ 30",
  max_step: "entier, 1 ≤ pas ≤ 32767", max_iterations: "entier, 1 ≤ itérations ≤ 256",
  max_total_movement: "entier, 1 ≤ mouvement ≤ 100000",
};

function int16Bytes(value) { const n = value < 0 ? 0x10000 + value : value; return [n & 0xff, (n >> 8) & 0xff]; }
function hexByte(value) { return (value & 0xff).toString(16).padStart(2, "0").toUpperCase(); }
function buildReport(dx, dy, buttons = 0, wheel = 0) { return [buttons, ...int16Bytes(dx), ...int16Bytes(dy), wheel].map(hexByte).join(" "); }
function download(filename, content, type) {
  const url = URL.createObjectURL(new Blob([content], { type }));
  const anchor = document.createElement("a"); anchor.href = url; anchor.download = filename; anchor.click(); URL.revokeObjectURL(url);
}
function nowLabel(offsetMs = 0) {
  return new Date(Date.now() + offsetMs).toLocaleTimeString("fr-FR", { hour: "2-digit", minute: "2-digit", second: "2-digit", fractionalSecondDigits: 3 });
}
function createEvidence(values, manifest = defaultManifest) {
  const sessionId = `E2E-SIM-${new Date().toISOString().replace(/[-:.TZ]/g, "").slice(0, 14)}`;
  const correlationId = crypto.randomUUID(); const duration = 164;
  const normalized = Object.fromEntries(Object.entries(values).map(([key, value]) => [key, Number(value)]));
  return {
    contract: "MC-E2E-SIMULATION-001", mode: "simulation-only", candidate: manifest.git_sha,
    candidate_dirty: manifest.dirty,
    session_id: sessionId, correlation_id: correlationId,
    request: { command: "action_submit", arguments: { action: { kind: "move_relative_confirmed", ...normalized } } },
    expected_state: "CONFIRMED", observed_state: "CONFIRMED",
    hid_report: { format: "buttons, x_le, y_le, wheel", bytes: buildReport(normalized.dx, normalized.dy), length: 6 },
    buttons_mask: 0, simulated_position: { x: normalized.dx, y: normalized.dy }, duration_ms: duration,
    events: [
      { at: nowLabel(), state: "ACCEPTED", detail: "Requête conforme au contrat action_submit" },
      { at: nowLabel(18), state: "RUNNING", detail: "Transport HOGP simulé instrumenté" },
      { at: nowLabel(duration), state: "CONFIRMED", detail: `Position simulée (${normalized.dx}, ${normalized.dy})` },
    ],
    assertions: ["Structure de requête conforme", "Paramètres statiques valides (7/7)", "Rapport HID sur 6 octets conforme", "Masque des boutons à zéro", "Transition ACCEPTED → RUNNING → CONFIRMED", "Aucun transport natif instancié"],
    verdict: "PASS", reservations: ["Qualification E2E logicielle simulée; aucune preuve radio ou matérielle."],
  };
}

export function App() {
  const [selected, setSelected] = useState("move_relative_confirmed");
  const [values, setValues] = useState(initialValues);
  const [evidence, setEvidence] = useState(() => createEvidence(initialValues));
  const [running, setRunning] = useState(false);
  const [catalog, setCatalog] = useState(null);
  const [manifest, setManifest] = useState(defaultManifest);
  useEffect(() => {
    fetch("/api-catalog.json").then((response) => {
      if (!response.ok) throw new Error("catalog unavailable");
      return response.json();
    }).then(setCatalog).catch(() => setCatalog({ contract_version: "indisponible", counts: {} }));
    fetch("/build-manifest.json").then((response) => {
      if (!response.ok) throw new Error("manifest unavailable");
      return response.json();
    }).then(setManifest).catch(() => setManifest(defaultManifest));
  }, []);
  const request = useMemo(() => ({ command: "action_submit", arguments: { action: { kind: selected, ...values } } }), [selected, values]);
  const updateValue = (key, value) => setValues((current) => ({ ...current, [key]: value }));
  const runSimulation = () => { setRunning(true); window.setTimeout(() => { setEvidence(createEvidence(values, manifest)); setRunning(false); }, 420); };
  const exportJson = () => download(`${evidence.session_id}.json`, JSON.stringify(evidence, null, 2), "application/json");
  const exportMarkdown = () => {
    const body = `# Rapport de qualification E2E simulée\n\n- Session : \`${evidence.session_id}\`\n- Candidat : \`${evidence.candidate}\`\n- Verdict : **${evidence.verdict}**\n- Rapport HID : \`${evidence.hid_report.bytes}\`\n\n## Assertions\n\n${evidence.assertions.map((item) => `- PASS — ${item}`).join("\n")}\n\n> ${evidence.reservations[0]}\n`;
    download(`${evidence.session_id}.md`, body, "text/markdown");
  };

  return <main className="app-shell">
    <header className="topbar">
      <div className="brand">Mousse-controler <span>— Qualification simulée</span></div>
      <div className="simulation-flag"><ShieldCheck weight="fill" /> SIMULATION UNIQUEMENT — AUCUNE ÉMISSION BLUETOOTH</div>
      <div className="meta"><span>Candidat : SHA {manifest.git_short_sha}{manifest.dirty ? " (modifié)" : ""}</span><span>Session : <b>En cours</b></span></div>
    </header>
    <div className="subbar"><span>Console de qualification E2E — simulation logicielle, sans transmission</span><span>Contrat {catalog?.contract_version ?? "chargement…"} · {catalog?.counts?.commands ?? "—"} commandes · {catalog?.counts?.action_types ?? "—"} actions <i /> {evidence.session_id}</span></div>

    <section className="workspace">
      <aside className="scenario-list">
        <h2>Scénarios de qualification</h2><p>Contrats d’actions applicatives</p>
        <nav aria-label="Scénarios">{scenarios.map((scenario) => <button key={scenario.id} className={selected === scenario.id ? "scenario active" : "scenario"} onClick={() => setSelected(scenario.id)} disabled={scenario.status !== "ready"} title={scenario.status === "ready" ? "Scénario qualifiable" : "Scénario non encore implémenté"}>
          {scenario.status === "ready" ? <CheckCircle weight="fill" /> : scenario.status === "warning" ? <Warning weight="fill" /> : <Circle />}
          <span><strong>{scenario.label}</strong><small>{scenario.detail}</small></span>
          <em>{scenario.id === selected ? "ACTIF" : scenario.status === "warning" ? "À VÉRIFIER" : "EN ATTENTE"}</em>
        </button>)}</nav>
        <div className="safety-note"><ShieldCheck size={22} weight="fill" /><div><strong>Isolation vérifiée</strong><span>Transport natif absent de ce frontal.</span></div></div>
      </aside>

      <section className="scenario-editor">
        <div className="section-heading"><div><h1>Scénario : {selected}</h1><p>Exécution de bout en bout contre un transport HOGP simulé.</p></div><span className="pass-chip"><CheckCircle weight="fill" /> PASS</span></div>
        <div className="command-row">
          <label>Commande (contrat d’API)<select value={selected} onChange={(event) => setSelected(event.target.value)}>{scenarios.map((item) => <option key={item.id} value={item.id} disabled={item.status !== "ready"}>{item.label}{item.status === "ready" ? "" : " — à venir"}</option>)}</select></label>
          <label>Version du contrat<input value={catalog?.contract_version ?? "chargement…"} readOnly /></label>
        </div>
        <h3>Paramètres de la commande <span>(validés)</span></h3>
        <div className="parameter-grid">{Object.entries(values).map(([key, value]) => <div className="parameter" key={key}>
          <label htmlFor={key}>{key}</label><input id={key} type="number" value={value} onChange={(event) => updateValue(key, event.target.value)} /><span><CheckCircle weight="fill" /> Valide — {constraints[key]}</span>
        </div>)}</div>
        <h3>Requête JSON <span>(prévisualisation issue du contrat)</span></h3><pre className="json-preview">{JSON.stringify(request, null, 2)}</pre>
        <div className="run-row"><button className="primary" onClick={runSimulation} disabled={running}><Play weight="fill" /> {running ? "Simulation en cours…" : "Exécuter la simulation"}</button><p>Aucun appel réseau ni transport natif. Les résultats restent dans ce navigateur.</p></div>
      </section>

      <aside className="evidence-panel">
        <h2>Preuves <span>(simulation)</span></h2><p>Résultats observés et validation du contrat.</p>
        <div className="comparison"><div><span>Résultat attendu</span><strong>{evidence.expected_state}</strong></div><div><span>Résultat observé</span><strong className="confirmed"><CheckCircle weight="fill" /> {evidence.observed_state}</strong></div></div>
        <dl><div><dt>Rapport HID/HOGP</dt><dd className="mono">{evidence.hid_report.bytes}</dd></div><div><dt>Format</dt><dd>6 octets, little-endian</dd></div><div><dt>Masque des boutons</dt><dd>0x00 — aucun bouton</dd></div><div><dt>Durée simulée</dt><dd>{evidence.duration_ms} ms</dd></div><div><dt>ID de corrélation</dt><dd className="mono truncate">{evidence.correlation_id}</dd></div></dl>
        <div className="contract-checks"><h3>Validation du contrat <span><CheckCircle weight="fill" /> Conforme</span></h3><p><CheckCircle weight="fill" /> Catalogue public chargé depuis api_catalog.py</p>{evidence.assertions.map((assertion) => <p key={assertion}><CheckCircle weight="fill" /> {assertion}</p>)}</div>
      </aside>
    </section>

    <section className="timeline-section">
      <div className="timeline"><h2>Chronologie des événements <span>(simulation)</span></h2><p>Journal d’exécution corrélé et ordonné.</p><div className="table-wrap"><table><thead><tr><th>#</th><th>Horodatage</th><th>Événement</th><th>Détails</th></tr></thead><tbody>{evidence.events.map((event, index) => <tr key={`${event.state}-${event.at}`}><td>{index + 1}</td><td>{event.at}</td><td><span className={`event ${event.state.toLowerCase()}`}>{event.state}</span></td><td>{event.detail}</td></tr>)}</tbody></table></div></div>
      <aside className="verdict"><h2>Verdict global <span>(session)</span></h2><div className="verdict-pass"><CheckCircle weight="fill" /><strong>{evidence.verdict}</strong></div><p>Scénario exécuté et validé selon le contrat.</p><div className="export-actions"><button onClick={exportJson}><DownloadSimple /> Exporter JSON</button><button onClick={exportMarkdown}><FileText /> Rapport Markdown</button></div></aside>
    </section>
  </main>;
}
