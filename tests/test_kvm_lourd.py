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


if __name__ == "__main__":
    unittest.main()
