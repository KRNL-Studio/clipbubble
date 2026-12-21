import json
import unittest
from pathlib import Path

from clipbubble import mascots
from clipbubble.mcp import Server

class Mascots(unittest.TestCase):
    def tool(self, tool, **a):
        r = Server().call(tool, a)
        return r["content"][0]["text"], r.get("isError", False)

    def test_add_set_remove_through_mcp(self):
        out, err = self.tool("mascot_add", name="Pink Pal", kind="blob", color="#FF6AD5")
        self.assertFalse(err, out)
        self.assertEqual(mascots.active_id(), "pink-pal")
        out, _ = self.tool("mascot_list")
        self.assertIn("pink-pal · Pink Pal · blob · custom · #FF6AD5  ← active", out)
        self.assertTrue(self.tool("mascot_add", name="Bad", kind="blob", color="pink")[1], "a blob needs a hex color")
        self.assertTrue(self.tool("mascot_set", id="nope")[1])
        self.assertFalse(self.tool("mascot_set", id="krnl")[1])
        self.assertEqual(mascots.active_id(), "krnl")
        self.assertTrue(self.tool("mascot_remove", id="krnl")[1], "built-ins stay")
        self.tool("mascot_set", id="pink-pal")
        self.assertFalse(self.tool("mascot_remove", id="pink-pal")[1])
        self.assertEqual(mascots.active_id(), "krnl", "removing the active one restores the mark")

    def test_image_mascot_from_svg(self):
        svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><circle cx="5" cy="5" r="5"/></svg>'
        m = mascots.add("Dot", "image", states={"idle": svg})
        self.assertEqual(mascots.frames(m), {"idle": str(mascots.FOLDER / "dot-idle.svg")})
        self.assertTrue(mascots.remove("dot"))
        self.assertFalse((mascots.FOLDER / "dot-idle.svg").exists())

    def test_legacy_tiles_use_the_static_krnl_mark(self):
        for earlier in ("blob", "cat", "classic", "unknown"):
            mascots.SETTINGS.write_text(json.dumps({"mascot": earlier, "other": 17}))
            self.assertEqual(mascots.active_id(), "krnl")
            self.assertEqual(mascots.frames(), {"idle": str(mascots.MARK)})
        self.assertIn("#FF5010", mascots.MARK.read_text())
        mascots.set_active("krnl")
        self.assertEqual(mascots.settings()["other"], 17)

    def test_custom_color_preserves_the_krnl_mark_and_stays_still(self):
        m = {"kind": "blob", "color": "#FF6AD5"}
        result = mascots.frames(m)
        self.assertEqual(set(result), {"idle"})
        self.assertEqual(Path(result["idle"]).read_text(), mascots.MARK.read_text().replace("#FF5010", "#FF6AD5"))
        self.assertEqual(mascots.frames(m), result)

    def test_dark_paper_uses_light_ink(self):
        path = mascots.frames({"kind": "blob", "color": "#161411"})["idle"]
        svg = Path(path).read_text()
        self.assertIn('fill="#FFFFFF"', svg)
        self.assertIn('fill="#161411"', svg)
