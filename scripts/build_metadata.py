"""从 Xcode 项目读取版本，生成本轮 Actions 共用的构建标识与产物路径。"""

import argparse
import re
from pathlib import Path


def metadata(project: Path, build_number: str) -> dict[str, str]:
    versions = set(re.findall(
        r"MARKETING_VERSION\s*=\s*([0-9]+\.[0-9]+\.[0-9]+)\s*;",
        project.read_text(encoding="utf-8-sig"),
    ))
    if len(versions) != 1:
        raise ValueError("App 与测试目标的版本必须一致，且采用 x.y.z")
    if not re.fullmatch(r"[1-9][0-9]*", build_number):
        raise ValueError("构建号必须是本轮 Actions 的正整数运行编号")
    version = versions.pop()
    label = f"v{version}({build_number})"
    return {
        "APP_VERSION": version,
        "BUILD_NUMBER": build_number,
        "BUILD_LABEL": label,
        "IPA_PATH": f"artifacts/Yomink-{label}-unsigned.ipa",
        "SYMBOLS_PATH": f"artifacts/Yomink-{label}.dSYM.zip",
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", type=Path, default=Path("Yomink.xcodeproj/project.pbxproj"))
    parser.add_argument("--build-number", required=True)
    args = parser.parse_args()
    for key, value in metadata(args.project, args.build_number).items():
        print(f"{key}={value}")
