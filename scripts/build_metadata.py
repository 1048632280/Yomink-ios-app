"""从 Xcode 项目读取版本，生成本轮 Actions 共用的构建标识与产物路径。"""

import argparse
import re
from pathlib import Path


def metadata(project: Path, build_number: str) -> dict[str, str]:
    # 先收集所有赋值，避免把不符合格式的目标过滤掉后误判为版本一致。
    text = project.read_text(encoding="utf-8-sig")
    versions = set()
    for assignment in re.finditer(r"\bMARKETING_VERSION[ \t]*=([^;\r\n]*;?)", text):
        match = re.fullmatch(r'\s*("?)([0-9]+\.[0-9]+\.[0-9]+)\1\s*;', assignment[1])
        if not match:
            raise ValueError(f"无效的版本赋值 {assignment[0]!r}，应采用 x.y.z")
        versions.add(match[2])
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
