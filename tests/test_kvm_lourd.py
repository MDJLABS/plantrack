"""Tests de la file d'attente kvm-lourd (fonctions pures uniquement)."""
import importlib.machinery
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

CHEMIN = Path(__file__).resolve().parent.parent / "deploiement" / "charge" / "kvm-lourd"
_loader = importlib.machinery.SourceFileLoader("kvm_lourd", str(CHEMIN))
_spec = importlib.util.spec_from_loader("kvm_lourd", _loader)
kl = importlib.util.module_from_spec(_spec)
sys.modules["kvm_lourd"] = kl
_loader.exec_module(kl)

GO = 1024 ** 3
MO = 1024 ** 2


def hist(type_, projet, pics=(), durees=()):
    h = [{"type": type_, "projet": projet, "pic": p} for p in pics]
    h += [{"type": type_, "projet": projet, "duree": d} for d in durees]
    return h


def entree(id_, qui, estimation, inscrit, etat="attente"):
    # pid fictif : gelee() rend False sur OSError
    return kl.Entree(id=id_, pid=999999999, debut_pid=0, qui=qui, type="gradle",
                     projet="p", estimation=estimation, inscrit_le=inscrit, etat=etat)


def meminfo(total_kb, dispo_kb, swap_kb=None):
    f = tempfile.NamedTemporaryFile("w", suffix=".meminfo", delete=False)
    f.write(f"MemTotal: {total_kb} kB\nMemAvailable: {dispo_kb} kB\n")
    if swap_kb is not None:
        f.write(f"SwapFree: {swap_kb} kB\n")
    f.close()
    return Path(f.name)


class TestEstimer(unittest.TestCase):
    T = kl.TypeLourd("tests", 1536 * MO, None, None)

    def test_moins_de_3_pics_inchange(self):
        self.assertEqual(kl.estimer(self.T, "p", hist("tests", "p", [100 * MO, 200 * MO])), self.T.depart)

    def test_3_pics_sous_le_depart(self):
        pics = [190 * MO] * 3
        self.assertEqual(kl.estimer(self.T, "p", hist("tests", "p", pics)), max(int(1.2 * 190 * MO), kl.PLANCHER_APPRIS))
        self.assertLess(kl.estimer(self.T, "p", hist("tests", "p", pics)), self.T.depart)

    def test_plancher_appris(self):
        pics = [10 * MO] * 3
        self.assertEqual(kl.estimer(self.T, "p", hist("tests", "p", pics)), 256 * MO)

    def test_au_dessus_du_plancher(self):
        pics = [690 * MO] * 3
        self.assertEqual(kl.estimer(self.T, "p", hist("tests", "p", pics)), int(1.2 * 690 * MO))


class TestCourte(unittest.TestCase):
    def test_deux_mesures_false(self):
        self.assertFalse(kl.courte("tests", "p", hist("tests", "p", durees=[10, 20]), 120))

    def test_trois_mesures_mediane_courte(self):
        self.assertTrue(kl.courte("tests", "p", hist("tests", "p", durees=[10, 50, 400]), 120))

    def test_mediane_longue(self):
        self.assertFalse(kl.courte("tests", "p", hist("tests", "p", durees=[100, 300, 400]), 120))

    def test_seuil_nul(self):
        self.assertFalse(kl.courte("tests", "p", hist("tests", "p", durees=[1, 1, 1]), 0))

    def test_autre_projet_ignore(self):
        self.assertFalse(kl.courte("tests", "p", hist("tests", "q", durees=[1, 1, 1]), 120))


class TestPeutPartirCourte(unittest.TestCase):
    def cas(self, dispo):
        devant = entree("a", "humain", int(3.9 * GO), 1)
        moi = entree("b", "agent", int(0.5 * GO), 2)
        return moi, [devant, moi], dispo

    def test_sans_courte_bloquee(self):
        moi, es, d = self.cas(int(2.9 * GO))
        self.assertFalse(kl.peut_partir(moi, es, d, 6 * GO, 0))

    def test_avec_courte_passe_devant(self):
        moi, es, d = self.cas(int(2.9 * GO))
        self.assertTrue(kl.peut_partir(moi, es, d, 6 * GO, 0, courte=True))

    def test_devant_rentre_bloque_meme_avec_courte(self):
        moi, es, d = self.cas(5 * GO)
        self.assertFalse(kl.peut_partir(moi, es, d, 6 * GO, 0, courte=True))

    def test_moi_trop_grosse(self):
        moi, es, d = self.cas(int(0.3 * GO))
        self.assertFalse(kl.peut_partir(moi, es, d, 6 * GO, 0, courte=True))

    def test_devant_geante_ne_bloque_plus(self):
        devant = entree("a", "humain", 8 * GO, 1)
        moi = entree("b", "agent", int(0.5 * GO), 2)
        self.assertFalse(kl.peut_partir(moi, [devant, moi], 3 * GO, 6 * GO, 0))
        self.assertTrue(kl.peut_partir(moi, [devant, moi], 3 * GO, 6 * GO, 0, courte=True))


if __name__ == "__main__":
    unittest.main()
