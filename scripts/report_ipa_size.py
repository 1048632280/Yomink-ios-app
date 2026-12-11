"""记录正式 IPA 的压缩体积、App 文件总量和 arm64 主程序代码段体积。"""

import argparse
import json
import plistlib
import struct
import uuid
import zipfile
from pathlib import Path


def measure(ipa: Path) -> dict:
    with zipfile.ZipFile(ipa) as archive:
        manifests = [name for name in archive.namelist()
                     if name.startswith("Payload/") and name.endswith(".app/Info.plist")
                     and name.count("/") == 2]
        if len(manifests) != 1:
            raise ValueError("IPA 必须包含一个主 App")
        prefix = manifests[0].removesuffix("Info.plist")
        info = plistlib.loads(archive.read(manifests[0]))
        binary = archive.read(prefix + info["CFBundleExecutable"])
        # 当前归档只包含 arm64，拒绝把其他格式错误地当成同一口径统计。
        magic, cpu, _, _, commands, command_bytes, _, _ = struct.unpack_from("<8I", binary)
        if magic != 0xFEEDFACF or cpu != 0x0100000C:
            raise ValueError("预期单架构 arm64 Mach-O")
        result = {
            "version": info["CFBundleShortVersionString"],
            "build": info["CFBundleVersion"],
            "ipa_bytes": ipa.stat().st_size,
            "app_file_bytes": sum(entry.file_size for entry in archive.infolist()
                                  if entry.filename.startswith(prefix) and not entry.is_dir()),
            "executable_bytes": len(binary),
        }
        offset = 32
        for _ in range(commands):
            command, size = struct.unpack_from("<II", binary, offset)
            if size < 8 or offset + size > 32 + command_bytes:
                raise ValueError("无效 Mach-O 加载命令")
            if command == 0x1B:
                result["executable_uuid"] = str(uuid.UUID(bytes=binary[offset + 8:offset + 24])).upper()
            elif command == 0x19:
                segment = struct.unpack_from("<II16sQQQQiiII", binary, offset)
                for index in range(segment[9]):
                    section = struct.unpack_from("<16s16sQQIIIIIIII", binary, offset + 72 + index * 80)
                    if section[0].rstrip(b"\0") == b"__text" and section[1].rstrip(b"\0") == b"__TEXT":
                        result["text_code_bytes"] = section[3]
            offset += size
        if "text_code_bytes" not in result or "executable_uuid" not in result:
            raise ValueError("主程序缺少代码段或 UUID")
        return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    report = json.dumps(measure(args.ipa), ensure_ascii=False, indent=2) + "\n"
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(report, encoding="utf-8")
    print(report, end="")
