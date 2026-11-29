/* CHECKER, fichier du moteur PlanTrack, remplacé à chaque mise à jour. Ne pas modifier : les réglages du site vivent dans lib/guide/ (hors de moteur/). */
/* ==============================================================================
 * Guide de test intégré - CAPTURE d'écran jointe à un « Non » ou un « Bloquant » (d314,
 * Mariella 29/11 : « je veux aussi pouvoir mettre une capture d'écran s'il y a un problème »).
 *
 * Module sans `node:*` : importé par la carte (navigateur) ET par `guide-actions.ts` (limites).
 * La réduction se fait dans le navigateur (canvas, JPEG) : une capture de téléphone pèse
 * souvent 2 à 5 Mo, la limite par défaut d'une action serveur Next est 1 Mo.
 * ============================================================================== */

export const MAX_CAPTURES = 3;
export const MAX_OCTETS_CAPTURE = 900 * 1024;
const COTE_MAX = 1600;

/** Dimensions réduites (le plus grand côté borné à `cote`, jamais agrandi). Pure, testée. */
export function dimensionsReduites(l: number, h: number, cote = COTE_MAX): { l: number; h: number } {
  if (l <= 0 || h <= 0) return { l: 0, h: 0 };
  const f = Math.min(1, cote / Math.max(l, h));
  return { l: Math.max(1, Math.round(l * f)), h: Math.max(1, Math.round(h * f)) };
}

/**
 * Réduit une image choisie ou collée en JPEG sous `MAX_OCTETS_CAPTURE`, ou rend `null` si ce
 * n'est pas une image lisible. Qualité dégressive, puis côté réduit si ça ne suffit pas.
 */
export async function reduireCapture(fichier: Blob): Promise<Blob | null> {
  if (!fichier.type.startsWith("image/")) return null;
  let bitmap: ImageBitmap;
  try {
    bitmap = await createImageBitmap(fichier);
  } catch {
    return null;
  }
  try {
    for (const cote of [COTE_MAX, 1200, 900]) {
      const { l, h } = dimensionsReduites(bitmap.width, bitmap.height, cote);
      if (!l || !h) return null;
      const toile = document.createElement("canvas");
      toile.width = l;
      toile.height = h;
      const ctx = toile.getContext("2d");
      if (!ctx) return null;
      ctx.fillStyle = "#fff"; // un PNG transparent ne devient pas noir en JPEG
      ctx.fillRect(0, 0, l, h);
      ctx.drawImage(bitmap, 0, 0, l, h);
      for (const q of [0.82, 0.7, 0.55]) {
        const b = await new Promise<Blob | null>((r) => toile.toBlob(r, "image/jpeg", q));
        if (b && b.size <= MAX_OCTETS_CAPTURE) return b;
      }
    }
    return null;
  } finally {
    bitmap.close?.();
  }
}
