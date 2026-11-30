// tests/guide/capture.test.ts : d314 - captures jointes à un Non/Bloquant (joindreCapture,
// retirerCapture, avis à la session) et reprise d'un guide d'un appareil à l'autre
// (fusionnerParPoint : la réponse la plus récente gagne ; resumeReprise/texteReprise).
//
// EXÉCUTION :
//   node --experimental-strip-types --import ./tests/guide/support/register.mjs \
//     tests/guide/capture.test.ts

import assert from "node:assert/strict";
import { access, mkdtemp, mkdir, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  fusionnerParPoint, resumeReprise, texteReprise, verdict, vide,
} from "../../.claude/hooks/plantrack_guide/moteur/guide-progress";
import { dimensionsReduites } from "../../.claude/hooks/plantrack_guide/moteur/guide-capture";
import { texteAvis } from "../../.claude/hooks/plantrack_guide/moteur/guide-avertir";
import { SCENARIOS } from "./fixtures/scenarios";

let passed = 0;
async function step(n: string, fn: () => Promise<void> | void) {
  try {
    await fn();
    passed++;
    console.log("ok -", n);
  } catch (e) {
    console.error("FAIL -", n, "\n", e);
    process.exitCode = 1;
  }
}

process.env.GUIDE_AVERTIR = "0";
const racine = await mkdtemp(join(tmpdir(), "plantrack-guide-capture-"));
await mkdir(join(racine, ".planning"), { recursive: true });
process.chdir(racine);
process.env.GUIDE_ACTIF = "1";
process.env.GUIDE_TEST_ADMIN = "1";

const { consignerPoint, joindreCapture, retirerCapture } = await import(
  "../../.claude/hooks/plantrack_guide/moteur/guide-actions.ts"
);

const principal = SCENARIOS["temoin-principal"]; // p1..p6
const ids = principal.etapes.map((e) => e.id);
const JPEG = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 4, 5, 6]);
const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0]);
const form = (o: Uint8Array, type = "image/jpeg") => {
  const fd = new FormData();
  fd.append("image", new Blob([o], { type }), "x");
  return fd;
};
const etat = async () => JSON.parse(await readFile(join(racine, ".planning", "guides-etat.json"), "utf8"));

await step("capture refusée tant que le point n'est pas Non/Bloquant", async () => {
  const r = await joindreCapture(principal.id, "p1", form(JPEG));
  assert.match(r.error ?? "", /Non ou Bloquant/);
  await consignerPoint(principal.id, "p1", "ok", undefined, false);
  const r2 = await joindreCapture(principal.id, "p1", form(JPEG));
  assert.match(r2.error ?? "", /Non ou Bloquant/);
});

await step("type vérifié par les octets, pas par le type annoncé", async () => {
  await consignerPoint(principal.id, "p2", "ko", undefined, false);
  const r = await joindreCapture(principal.id, "p2", form(new TextEncoder().encode("<script>"), "image/png"));
  assert.match(r.error ?? "", /pas une image/);
});

await step("image trop lourde refusée", async () => {
  const gros = new Uint8Array(900 * 1024 + 1);
  gros.set(JPEG);
  const r = await joindreCapture(principal.id, "p2", form(gros));
  assert.match(r.error ?? "", /trop lourde/);
});

await step("étape ou scénario inconnu, hors admin : refusé", async () => {
  assert.match((await joindreCapture(principal.id, "__proto__", form(JPEG))).error ?? "", /étape inconnue/);
  assert.match((await joindreCapture("nope", "p2", form(JPEG))).error ?? "", /scénario inconnu/);
  process.env.GUIDE_TEST_ADMIN = "0";
  assert.match((await joindreCapture(principal.id, "p2", form(JPEG))).error ?? "", /admin/);
  process.env.GUIDE_TEST_ADMIN = "1";
});

let premiere = "";
await step("capture jointe : fichier écrit, chemin dans le registre, 3 au plus", async () => {
  const r = await joindreCapture(principal.id, "p2", form(JPEG));
  assert.equal(r.error, null);
  premiere = r.chemin!;
  assert.match(premiere, /^\.planning\/guides-captures\/temoin-principal\/p2-\d+\.jpg$/);
  await access(join(racine, premiere));
  const r2 = await joindreCapture(principal.id, "p2", form(PNG, "image/png"));
  assert.match(r2.chemin ?? "", /\.png$/);
  await new Promise((ok) => setTimeout(ok, 2));
  const r3 = await joindreCapture(principal.id, "p2", form(JPEG));
  assert.equal(r3.error, null);
  const r4 = await joindreCapture(principal.id, "p2", form(JPEG));
  assert.match(r4.error ?? "", /3 captures au plus/);
  assert.equal((await etat())[principal.id].verdicts.p2.captures.length, 3);
});

await step("la confirmation de la remarque garde les captures", async () => {
  await consignerPoint(principal.id, "p2", "ko", "le bouton est caché");
  const x = (await etat())[principal.id].verdicts.p2;
  assert.equal(x.note, "le bouton est caché");
  assert.equal(x.captures.length, 3);
});

await step("retrait : seulement un chemin listé, fichier supprimé", async () => {
  assert.match((await retirerCapture(principal.id, "p2", "../../etc/passwd")).error ?? "", /inconnue/);
  assert.match((await retirerCapture(principal.id, "p2", ".planning/guides-etat.json")).error ?? "", /inconnue/);
  const r = await retirerCapture(principal.id, "p2", premiere);
  assert.equal(r.error, null);
  assert.equal(r.captures!.length, 2);
  await assert.rejects(access(join(racine, premiere)));
});

await step("nouveau clic Non : repart sans capture (comme la carte)", async () => {
  await consignerPoint(principal.id, "p4", "ko", undefined, false);
  assert.equal((await joindreCapture(principal.id, "p4", form(JPEG))).error, null);
  await consignerPoint(principal.id, "p4", "ko", undefined, false);
  assert.equal((await etat())[principal.id].verdicts.p4.captures, undefined);
});

await step("passage à ok : les captures sont détachées du point", async () => {
  await consignerPoint(principal.id, "p2", "ok", undefined, false);
  assert.equal((await etat())[principal.id].verdicts.p2.captures, undefined);
});

await step("texteAvis cite les captures en chemin absolu (et rien sans capture)", () => {
  const sans = texteAvis(principal, { p3: { v: "ko", a: "2026-11-29T10:00:00Z" } }, "point", "p3", racine);
  assert.doesNotMatch(sans, /capture/i);
  const avec = texteAvis(principal, {
    p3: { v: "ko", a: "2026-11-29T10:00:00Z", captures: [".planning/guides-captures/temoin-principal/p3-1.jpg"] },
  }, "point", "p3", racine);
  assert.ok(avec.includes(join(racine, ".planning/guides-captures/temoin-principal/p3-1.jpg")), avec);
});

await step("fusion : la réponse la plus récente gagne, côté serveur", () => {
  let local = verdict(vide(principal.id), "p1", "ko");
  local = { ...local, quand: { p1: "2026-11-29T10:00:00.000Z" } };
  const p = fusionnerParPoint(local, { p1: { v: "ok", a: "2026-11-29T11:00:00.000Z" } }, ids);
  assert.equal(p.verdicts.p1, "ok");
});

await step("fusion : la réponse la plus récente gagne, côté appareil", () => {
  let local = verdict(vide(principal.id), "p1", "ok");
  local = { ...local, quand: { p1: "2026-11-29T12:00:00.000Z" } };
  const p = fusionnerParPoint(local, { p1: { v: "ko", a: "2026-11-29T11:00:00.000Z" } }, ids);
  assert.equal(p.verdicts.p1, "ok");
});

await step("fusion : un point jugé ailleurs s'ajoute et la reprise saute au premier libre", () => {
  const local = verdict(vide(principal.id), "p1", "ok");
  const p = fusionnerParPoint(local, { p2: { v: "ok", a: "2026-11-29T11:00:00.000Z" } }, ids);
  assert.equal(p.verdicts.p2, "ok");
  assert.equal(p.index, 2);
});

await step("resumeReprise + texteReprise", () => {
  assert.equal(resumeReprise(vide(principal.id), ids), null);
  const p = {
    ...vide(principal.id), index: 3,
    verdicts: { p1: "ok", p2: "ko", p3: "ok" } as const,
    quand: { p1: "2026-11-29T10:00:00.000Z", p3: "2026-11-29T18:05:00.000Z", p2: "2026-11-29T12:00:00.000Z" },
  };
  const r = resumeReprise(p, ids)!;
  assert.deepEqual({ ...r }, { point: 4, faits: 3, total: 6, dernier: "2026-11-29T18:05:00.000Z" });
  assert.match(texteReprise(r), /^Tu en es au point 4 sur 6 - 3 faits, dernier le 29\/11 à \d\dh05$/);
  assert.equal(texteReprise({ point: 1, faits: 0, total: 6, dernier: null }), "Tu en es au point 1 sur 6 - aucun fait");
});

await step("b59 : recommencer efface les réponses du registre, garde les marques de correction", async () => {
  const { recommencerGuide } = await import("../../.claude/hooks/plantrack_guide/moteur/guide-actions.ts");
  await consignerPoint(principal.id, "p1", "ok", undefined, false);
  const e = await etat();
  e[principal.id].corriges = { p5: "2026-11-30T10:00:00.000Z" };
  e[principal.id].fini = "2026-11-30T10:00:00.000Z";
  const { writeFile } = await import("node:fs/promises");
  await writeFile(join(racine, ".planning", "guides-etat.json"), JSON.stringify(e));
  assert.equal((await recommencerGuide(principal.id)).error, null);
  const x = (await etat())[principal.id];
  assert.deepEqual(x.verdicts, {});
  assert.equal(x.fini, undefined);
  assert.deepEqual(x.corriges, { p5: "2026-11-30T10:00:00.000Z" });
  process.env.GUIDE_TEST_ADMIN = "0";
  assert.match((await recommencerGuide(principal.id)).error ?? "", /admin/);
  process.env.GUIDE_TEST_ADMIN = "1";
});

await step("dimensionsReduites : 1600 px au plus, jamais agrandi", () => {
  assert.deepEqual(dimensionsReduites(3200, 1600), { l: 1600, h: 800 });
  assert.deepEqual(dimensionsReduites(800, 600), { l: 800, h: 600 });
  assert.deepEqual(dimensionsReduites(0, 10), { l: 0, h: 0 });
});

console.log(`${passed} test(s) passé(s)`);
