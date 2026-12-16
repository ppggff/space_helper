"""Geometry checks for Dock artwork. No external renderers required."""
import unittest
import xml.etree.ElementTree as ET

from generate_app_icons import PALETTES, SVG, artwork


def geometry(name):
    root = ET.fromstring(artwork(name))
    # Paint definitions may vary. All transforms, paths, sizes and stroke widths must agree.
    root.remove(root.find(SVG + "defs"))
    for node in root.iter():
        for attribute in ("fill", "stroke"):
            node.attrib.pop(attribute, None)
    return ET.tostring(root)


class AppIconTests(unittest.TestCase):
    def test_variants_share_ember_geometry(self):
        self.assertEqual(set(PALETTES), {"Graphite", "Silver", "Signal"})
        reference = geometry("Ember")
        for name in PALETTES:
            with self.subTest(name=name):
                self.assertEqual(geometry(name), reference)

    def test_paint_references_resolve(self):
        for name in ("Ember", *PALETTES):
            with self.subTest(name=name):
                root = ET.fromstring(artwork(name))
                ids = [node.attrib["id"] for node in root.iter() if "id" in node.attrib]
                self.assertEqual(len(ids), len(set(ids)))
                for node in root.iter():
                    for value in node.attrib.values():
                        if value.startswith("url(#"):
                            self.assertIn(value[5:-1], ids)


if __name__ == "__main__":
    unittest.main()
