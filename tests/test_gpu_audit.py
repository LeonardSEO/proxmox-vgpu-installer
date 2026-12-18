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
