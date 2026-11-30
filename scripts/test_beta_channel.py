#!/usr/bin/env python3
"""测试版通道：正式版默认 stable、读正式源；beta 只靠 Info.plist 的 DDUpdateChannel 切，不按包名判断。"""
import pathlib, re
root = pathlib.Path(__file__).resolve().parent.parent
y = (root / "project.yml").read_text()
assert re.search(r"^\s+DD_UPDATE_CHANNEL: stable$", y, re.M), "工程默认通道必须是 stable"
assert 'DDUpdateChannel: "$(DD_UPDATE_CHANNEL)"' in y
assert "PRODUCT_BUNDLE_IDENTIFIER: me.rrmm.douduo\n" in y, "正式版包名不能改"
u = (root / "DouDuo/UpdateChecker.swift").read_text()
assert '"https://dl.oneduo.app/douduo/douduo.json"' in u and '"https://dl.oneduo.app/douduo-beta/douduo-beta.json"' in u
assert '["DDUpdateChannel"]' in u and '?? "stable"' in u, "读不到通道键时按正式版处理"
src = "\n".join(p.read_text() for p in (root / "DouDuo").rglob("*.swift"))
assert not re.search(r"bundleIdentifier[^\n]*(hasSuffix|==|contains)", src), "不许按包名区分功能"
assert (root / "DouDuo/Assets.xcassets/AppIconBeta.appiconset/icon-1024.png").is_file()
print("ok beta channel")
