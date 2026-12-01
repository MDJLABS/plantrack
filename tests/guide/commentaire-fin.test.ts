// tests/guide/commentaire-fin.test.ts : d325 - commentaire libre et captures à la carte de fin
// d'un guide (joindreCaptureFin, retirerCaptureFin, etatFinGuide, consignerGuide avec
// commentaire, texteAvis "fin", compte rendu).
//
// EXÉCUTION :
//   node --experimental-strip-types --import ./tests/guide/support/register.mjs \
//     tests/guide/commentaire-fin.test.ts

import assert from "node:assert/strict";
import { access, mkdtemp, mkdir, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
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
const racine = await mkdtemp(join(tmpdir(), "plantrack-guide-fin-"));
await mkdir(join(racine, ".planning"), { recursive: true });
process.chdir(racine);
process.env.GUIDE_ACTIF = "1";
process.env.GUIDE_TEST_ADMIN = "1";

const { consignerPoint, consignerGuide, joindreCaptureFin, retirerCaptureFin, etatFinGuide } = await import(
  "../../.claude/hooks/plantrack_guide/moteur/guide-actions.ts"
);

const principal = SCENARIOS["temoin-principal"];
const ids = principal.etapes.map((e) => e.id);
const JPEG = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 4, 5, 6]);
const form = (o: Uint8Array, type = "image/jpeg") => {
  const fd = new FormData();
  fd.append("image", new Blob([o], { type }), "x");
  return fd;
};
const etat = async () => JSON.parse(await readFile(join(racine, ".planning", "guides-etat.json"), "utf8"));
const retours = () => readFile(join(racine, ".planning", "retours-tests.md"), "utf8").catch(() => "");

for (const id of ids) await consignerPoint(principal.id, id, "ok", undefined, false);

await step("la fin n'est pas encore prise : le formulaire serait proposé", async () => {
  const r = await etatFinGuide(principal.id);
  assert.equal(r.error, null);
  assert.equal(r.consigne, false);
  assert.deepEqual(r.capturesFin, []);
});

let premiere = "";
await step("capture de fin acceptée sans verdict ko, rangée en fin-<ts>", async () => {
  const r = await joindreCaptureFin(principal.id, form(JPEG));
  assert.equal(r.error, null);
  premiere = r.chemin!;
  assert.match(premiere, /^\.planning\/guides-captures\/temoin-principal\/fin-\d+\.jpg$/);
  await access(join(racine, premiere));
  assert.deepEqual((await etat())[principal.id].capturesFin, [premiere]);
  assert.deepEqual((await etatFinGuide(principal.id)).capturesFin, [premiere]);
});

await step("refus : type non image, hors admin, scénario inconnu, trop lourde", async () => {
  assert.match((await joindreCaptureFin(principal.id, form(new TextEncoder().encode("<script>"), "image/png"))).error ?? "", /pas une image/);
  assert.match((await joindreCaptureFin("nope", form(JPEG))).error ?? "", /scénario inconnu/);
  const gros = new Uint8Array(900 * 1024 + 1);
  gros.set(JPEG);
  assert.match((await joindreCaptureFin(principal.id, form(gros))).error ?? "", /trop lourde/);
  process.env.GUIDE_TEST_ADMIN = "0";
  assert.match((await joindreCaptureFin(principal.id, form(JPEG))).error ?? "", /admin/);
  process.env.GUIDE_TEST_ADMIN = "1";
});

await step("limite de 3 captures de fin", async () => {
  await new Promise((ok) => setTimeout(ok, 2));
  assert.equal((await joindreCaptureFin(principal.id, form(JPEG))).error, null);
  await new Promise((ok) => setTimeout(ok, 2));
  assert.equal((await joindreCaptureFin(principal.id, form(JPEG))).error, null);
  assert.match((await joindreCaptureFin(principal.id, form(JPEG))).error ?? "", /3 captures au plus/);
});

await step("retrait : seulement un chemin listé, fichier supprimé", async () => {
  assert.match((await retirerCaptureFin(principal.id, "../../etc/passwd")).error ?? "", /inconnue/);
  assert.match((await retirerCaptureFin(principal.id, ".planning/guides-etat.json")).error ?? "", /inconnue/);
  const r = await retirerCaptureFin(principal.id, premiere);
  assert.equal(r.error, null);
  assert.equal(r.captures!.length, 2);
  await assert.rejects(access(join(racine, premiere)));
});

await step("consignerGuide avec commentaire : état, compte rendu, avis à la session", async () => {
  const r = await consignerGuide(principal.id, "  Tout va bien,\nsauf `la lenteur`.  ");
  assert.equal(r.error, null);
  assert.equal(r.statut, "valide");
  const e = (await etat())[principal.id];
  assert.match(e.commentaire, /^Tout va bien,\nsauf/);
  assert.equal(e.capturesFin.length, 2);
  assert.ok(e.fini);
  const md = await retours();
  assert.match(md, /son commentaire sur le guide/);
  assert.match(md, /Tout va bien, sauf/);
  assert.ok(md.includes(join(racine, e.capturesFin[0])), md);
  const avis = texteAvis(principal, e.verdicts, "fin", undefined, racine, e);
  assert.match(avis, /Son commentaire sur le guide : « Tout va bien, sauf 'la lenteur'\. »/);
  assert.ok(avis.includes(`Ses captures de fin, à regarder : ${join(racine, e.capturesFin[0])}`), avis);
});

await step("fin déjà prise : plus de formulaire, ni de capture de fin, ni de commentaire écrasé", async () => {
  const r = await etatFinGuide(principal.id);
  assert.equal(r.consigne, true);
  assert.deepEqual(r.capturesFin, []);
  const avant = (await etat())[principal.id];
  const r2 = await consignerGuide(principal.id, "autre chose");
  assert.equal(r2.error, null);
  assert.equal((await etat())[principal.id].commentaire, avant.commentaire);
});

await step("sans commentaire ni capture : l'avis de fin reste inchangé", () => {
  const avis = texteAvis(principal, {}, "fin", undefined, racine);
  assert.doesNotMatch(avis, /commentaire|captures de fin/);
});

await step("commentaire borné à 4000 caractères", async () => {
  const autre = SCENARIOS["temoin-secondaire"] ?? Object.values(SCENARIOS).find((s) => s.id !== principal.id);
  assert.ok(autre);
  for (const e of autre!.etapes) await consignerPoint(autre!.id, e.id, "ok", undefined, false);
  await consignerGuide(autre!.id, "x".repeat(9000));
  assert.equal((await etat())[autre!.id].commentaire.length, 4000);
});

console.log(`${passed} étape(s) ok`);
