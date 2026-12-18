import unittest

from gpu_audit import audit, devices, matrix


class AuditTest(unittest.TestCase):
    def test_device_variants_and_missing_ids(self):
        products = devices("""| Product Name | PCI ID |
| --- | --- |
| NVIDIA A | 1ABC 10DE 0011 |
| NVIDIA B | 1ABC 10DE 0012 |
| NVIDIA C | 2BBB |
""")
        self.assertEqual(products["1abc"], {"NVIDIA A", "NVIDIA B"})
        report = audit({"1abc": ("D", "No", [])}, [], products, {})
        self.assertEqual(report[2][2], [("1abc", "D", "NVIDIA A, NVIDIA B")])
        self.assertEqual(report[3][2], [("2bbb", "NVIDIA C")])

    def test_release_bounds_and_ambiguous_names(self):
        limits = matrix("""<table><tr><th>GPU Name</th><th>First Supported vGPU Software Release</th>
<th>Last Supported vGPU Software Release Branch</th></tr>
<tr><td>NVIDIA A</td><td>16.2</td><td>19</td></tr>
<tr><td>NVIDIA A Server Edition</td><td>20.0</td><td>TBD</td></tr></table>""")
        local = {"1234": ("A", "Native", ["16", "19", "20"])}
        report = audit(local, ["16.1", "16.2", "16.10", "19.8", "20.0"], {}, limits)
        self.assertEqual(report[0][2], [("1234", "NVIDIA A", "16.1, 20.0")])
        self.assertEqual(report[1][2], [("NVIDIA A Server Edition", "20.0", "TBD")])

    def test_missing_sources_fail(self):
        for parse in (devices, matrix):
            with self.assertRaises(ValueError):
                parse("<html>Unavailable</html>")


class ProposalTest(unittest.TestCase):
    def test_exact_kvm_device_and_complete_branches_only(self):
        from gpu_proposals import additions, kvm_models, nvidia_chips
        kvm = kvm_models("""<table><tr><th>GPU</th><th>Linux with KVM</th></tr>
<tr><td>NVIDIA A</td></tr></table>""")
        chips = nvidia_chips("10de  NVIDIA\n\t1234  GB203GL [A]\n1234  Other\n\t1234  GA100 [B]")
        limits = {"NVIDIA A": ((19, 2), 20)}
        products = {"1234": {"NVIDIA A"}}

        def candidates(local, devices, models):
            return list(additions(local, ["21.0", "20.1", "20.0", "19.2", "19.0"],
                                  devices, limits, models, chips))

        self.assertEqual(candidates({}, products, kvm), ["10de|1234|NVIDIA A|Native|20|GB203GL"])
        self.assertFalse(candidates({"1234": ()}, products, kvm))
        self.assertFalse(candidates({}, products, set()))
        self.assertFalse(candidates({}, {"1234": {"NVIDIA A", "Other"}}, kvm))
        self.assertFalse(candidates({}, {**products, "5678": {"NVIDIA A"}}, kvm))

    def test_new_model_without_mapping_is_recorded_once(self):
        from pathlib import Path
        from tempfile import TemporaryDirectory
        from gpu_proposals import propose
        with TemporaryDirectory() as tmp:
            data = Path(tmp)
            baseline = data / "nvidia-vgpu-models.txt"
            baseline.write_text("Old model\n")
            args = (data, {}, [], {}, {"New model": ((21, 1), None)}, set(), {})
            self.assertIn("New model", propose(*args))
            self.assertEqual(baseline.read_text(), "New model\nOld model\n")
            self.assertFalse((data / "gpu_info.psv").exists())
            self.assertIsNone(propose(*args))

    def test_invalid_sources_do_not_create_proposals(self):
        from gpu_proposals import kvm_models, nvidia_chips
        for parse in (kvm_models, nvidia_chips):
            with self.assertRaises(ValueError):
                parse("Unavailable")
