const DIRECT_COMMANDS = new Set([
  "api_catalog", "position_status", "move", "click", "buttons", "scroll", "stop",
  "capabilities", "action_submit",
]);
const STATEFUL_COMMANDS = new Set([
  "action_status", "action_cancel", "action_pause", "action_resume", "action_continue",
  "action_list", "action_events", "sequence_start", "sequence_pause", "sequence_resume",
  "sequence_next", "sequence_skip", "sequence_stop", "sequence_status",
]);

export function buildMirrorCoverage(catalog) {
  if (!catalog) return { rows: [], counts: { mirrored: 0, partial: 0, unavailable: 0, total: 0 } };
  const commandRows = (catalog.commands ?? []).map((item) => {
    if (DIRECT_COMMANDS.has(item.name)) return { family: "Commande", name: item.name, support: "mirrored", reason: "Exécutée par le véritable CommandGateway et le transport HOGP réel." };
    if (STATEFUL_COMMANDS.has(item.name)) return { family: "Commande", name: item.name, support: "partial", reason: "Contrat présent ; persistance de session à ajouter au harness." };
    if (item.availability?.requirement === "captures") return { family: "Commande", name: item.name, support: "unavailable", reason: "Nécessite le sous-système de capture de production." };
    return { family: "Commande", name: item.name, support: "partial", reason: "Contrat présent ; dépendance de production non reproduite." };
  });
  const actionRows = (catalog.action_types ?? []).map((item) => ({
    family: "Action", name: item.name,
    support: item.name === "move_to" || item.name === "drag" || item.name === "move_with_buttons" ? "partial" : "mirrored",
    reason: item.name === "move_to" || item.name === "drag" || item.name === "move_with_buttons"
      ? "Moteur réel disponible ; qualification spécifique requise pour cette action."
      : "Exécutée par le véritable ActionExecutor et le transport HOGP réel.",
  }));
  const eventRows = (catalog.websocket_events ?? []).map((item) => ({ family: "Événement", name: item.name, support: "partial", reason: "État terminal observé via l'API ; connexion WebSocket dédiée non ouverte par la console." }));
  const rows = [...commandRows, ...actionRows, ...eventRows];
  const counts = { mirrored: 0, partial: 0, unavailable: 0, total: rows.length };
  for (const row of rows) counts[row.support] += 1;
  return { rows, counts };
}

function signed16(low, high) {
  const value = low | (high << 8);
  return value >= 0x8000 ? value - 0x10000 : value;
}

export function buildPointerPath(hidReports = [], origin = { x: 0, y: 0 }) {
  let x = origin.x, y = origin.y;
  const points = [{ x, y }];
  for (const report of hidReports) {
    if (report.source_event !== "move" || !Array.isArray(report.raw)) continue;
    x += signed16(report.raw[1], report.raw[2]);
    y += signed16(report.raw[3], report.raw[4]);
    points.push({ x, y });
  }
  return points;
}
