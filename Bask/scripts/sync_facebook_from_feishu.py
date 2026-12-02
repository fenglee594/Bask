#!/usr/bin/env python3
"""Sync Facebook configuration from one row of the Feishu project spreadsheet."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile


SPREADSHEET_TOKEN = "Nozmsr7mEh2erBtWRL0cWXTqnQg"


class SyncError(Exception):
    pass


def feishu_get(endpoint, params=None):
    cli = shutil.which("lark-cli") or str(Path.home() / ".local/bin/lark-cli")
    command = [cli, "api", "GET", endpoint, "--as", "user", "--format", "json"]
    if params is not None:
        command.extend(["--params", json.dumps(params)])
    try:
        result = subprocess.run(
            command,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=60,
        )
    except FileNotFoundError as error:
        raise SyncError("找不到 lark-cli，请先安装飞书 CLI 并完成个人授权。") from error
    except subprocess.TimeoutExpired as error:
        raise SyncError("读取飞书表格超时，请重试。") from error

    if result.returncode != 0:
        raise SyncError(f"读取飞书表格失败（CLI 退出码 {result.returncode}）。"
                        "请用 lark-cli auth status 检查个人授权及表格读取权限。")
    try:
        payload = json.loads(result.stdout)
        if payload.get("ok") is True and isinstance(payload.get("data"), dict):
            return payload["data"]
    except (AttributeError, ValueError) as error:
        raise SyncError("飞书 CLI 返回了无法识别的表格数据。") from error
    raise SyncError("飞书 CLI 返回了无法识别的表格数据。")


def read_ranges(sheet_id, *ranges):
    endpoint = f"/open-apis/sheets/v2/spreadsheets/{SPREADSHEET_TOKEN}/values_batch_get"
    data = feishu_get(endpoint, {
        "ranges": ",".join(f"{sheet_id}!{cell_range}" for cell_range in ranges),
        "valueRenderOption": "ToString",
    })
    values = data.get("valueRanges")
    if not isinstance(values, list) or len(values) != len(ranges):
        raise SyncError("飞书返回的表格范围数量与请求不符。")
    return [item.get("values") or [] for item in values], data.get("revision")


def candidate_sheets(header_row):
    endpoint = f"/open-apis/sheets/v3/spreadsheets/{SPREADSHEET_TOKEN}/sheets/query"
    sheets = feishu_get(endpoint).get("sheets")
    if not isinstance(sheets, list):
        raise SyncError("飞书没有返回有效的工作表列表。")
    for sheet in sheets:
        grid = sheet.get("grid_properties") or {}
        if (sheet.get("resource_type") == "sheet" and not sheet.get("hidden")
                and grid.get("column_count", 0) >= 25 and grid.get("row_count", 0) > header_row):
            yield sheet["sheet_id"]


def column_for(header, name):
    columns = [chr(ord("A") + index) for index, cell in enumerate(header)
               if isinstance(cell, str) and cell.strip() == name]
    if len(columns) != 1:
        raise SyncError(f"表头「{name}」出现了 {len(columns)} 次，请检查工作表和表头行。")
    return columns[0]


def first_cell(rows):
    return rows[0][0] if rows and rows[0] else None


def match_project(cell, project):
    return isinstance(cell, str) and cell.strip() == project


def find_project(project, match_column, header_row, sheet_id):
    matches = []
    first_data_row = header_row + 1
    fields = dict.fromkeys((match_column, "应用", "fb_appid", "fb_clienttoken"))
    for candidate in [sheet_id] if sheet_id else candidate_sheets(header_row):
        [header_rows], header_revision = read_ranges(candidate, f"A{header_row}:Y{header_row}")
        header = header_rows[0] if header_rows else []
        if not sheet_id and not set(fields).issubset({cell.strip() for cell in header if isinstance(cell, str)}):
            continue
        columns = {field: column_for(header, field) for field in fields}
        project_column = columns[match_column]
        [projects], project_revision = read_ranges(candidate, f"{project_column}{first_data_row}:{project_column}")
        matches.extend((candidate, number, columns, header_revision, project_revision)
                       for number, cells in enumerate(projects, first_data_row)
                       if cells and match_project(cells[0], project))
    if len(matches) != 1:
        raise SyncError(f"在「{match_column}」列精确匹配到 {len(matches)} 条项目记录，需要唯一记录。")
    return matches[0]


def fetch_config(sheet_id, project, match_column, header_row):
    sheet_id, row, columns, header_revision, project_revision = find_project(project, match_column, header_row, sheet_id)
    ranges = [f"{column}{row}:{column}{row}" for column in columns.values()]
    values, config_revision = read_ranges(sheet_id, *ranges)
    cells = {field: first_cell(rows) for field, rows in zip(columns, values)}
    revisions = {revision for revision in (header_revision, project_revision, config_revision)
                 if revision is not None}
    if len(revisions) > 1 or not match_project(cells[match_column], project):
        raise SyncError("读取期间工作表发生变化，请重新同步。")

    app_id = cells["fb_appid"]
    if type(app_id) is int and 0 < app_id < 10**15:
        app_id = str(app_id)
    if not isinstance(app_id, str) or not re.fullmatch(r"[0-9]+", app_id.strip()):
        raise SyncError("fb_appid 必须是完整的数字 ID。长 ID 请在飞书中以纯文本保存。")

    client_token = cells["fb_clienttoken"]
    if not isinstance(client_token, str) or not re.fullmatch(r"\S+", client_token.strip()):
        raise SyncError("fb_clienttoken 为空或含有空白字符，请检查单元格。")

    display_name = cells["应用"]
    if not isinstance(display_name, str) or not display_name.strip():
        raise SyncError("匹配行的「应用」名称为空，无法同步 FacebookDisplayName。")

    return {
        "FacebookAppID": app_id.strip(),
        "FacebookClientToken": client_token.strip(),
        "FacebookDisplayName": display_name.strip(),
    }


def xcode_projects(directory, search_parents):
    directories = (directory, *directory.parents) if search_parents else (directory,)
    for folder in directories:
        projects = sorted(path for path in folder.glob("*.xcodeproj")
                          if path.is_dir() and path.name != "Pods.xcodeproj")
        if projects:
            return projects
    return sorted(path for path in directory.glob("*/*.xcodeproj")
                  if path.is_dir() and path.name != "Pods.xcodeproj")


def find_info_plist(directory, project, search_parents):
    targets = []
    for xcode_project in xcode_projects(directory, search_parents):
        command = ["xcodebuild", "-project", str(xcode_project), "-alltargets",
                   "-configuration", "Release", "-skipPackageUpdates",
                   "-showBuildSettings", "-json"]
        try:
            result = subprocess.run(command, capture_output=True, text=True, timeout=60, check=True)
            settings = json.loads(result.stdout)
        except (subprocess.SubprocessError, OSError, ValueError) as error:
            raise SyncError(f"无法读取 {xcode_project.name} 的 Release 构建设置，请用 --plist 指定文件。") from error

        for entry in settings:
            build = entry["buildSettings"]
            if build.get("PRODUCT_TYPE") != "com.apple.product-type.application":
                continue
            source = build.get("INFOPLIST_FILE")
            path = (Path(build.get("PROJECT_DIR") or xcode_project.parent) / source).resolve() if source else None
            names = (entry.get("target"), build.get("PRODUCT_NAME"), build.get("PRODUCT_BUNDLE_IDENTIFIER"))
            targets.append((path, names))

    matched = {path for path, names in targets if project in names}
    paths = matched or {path for path, _ in targets}
    if len(paths) != 1:
        raise SyncError("无法唯一定位 Xcode 应用的 Info.plist，请在工程目录运行或用 --plist 指定文件。")
    path = paths.pop()
    if path is None or not path.is_file():
        raise SyncError("Xcode 应用没有可写入的源 Info.plist，请用 --plist 指定文件。")
    return path


def update_plist(path, values, check):
    original = path.read_bytes()
    config = plistlib.loads(original)
    if not isinstance(config, dict):
        raise SyncError("Info.plist 的根节点必须是字典。")
    changed = [key for key, value in values.items() if config.get(key) != value]
    if check or not changed:
        return changed

    config.update(values)
    fmt = plistlib.FMT_BINARY if original.startswith(b"bplist00") else plistlib.FMT_XML
    content = plistlib.dumps(config, fmt=fmt, sort_keys=False)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as output:
        temp_path = Path(output.name)
        try:
            output.write(content)
            output.close()
            temp_path.chmod(stat.S_IMODE(path.stat().st_mode))
            if path.read_bytes() != original:
                raise SyncError("Info.plist 在同步期间发生变化，请重试。")
            temp_path.replace(path)
        finally:
            temp_path.unlink(missing_ok=True)
    return changed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sheet-id", help="工作表链接中 sheet= 后面的 ID，默认自动匹配工作表")
    parser.add_argument("--project", required=True, help="要精确匹配的项目名称或包名")
    parser.add_argument("--match-column", choices=("应用", "原名称", "包名"), default="应用")
    parser.add_argument("--header-row", type=int, default=1, help="表头行号，默认 1")
    location = parser.add_mutually_exclusive_group()
    location.add_argument("--project-dir", type=Path, help="Xcode 工程目录，默认从当前目录定位")
    location.add_argument("--plist", type=Path, help="直接指定目标 Info.plist")
    parser.add_argument("--check", action="store_true", help="验证匹配并报告差异，不写入文件")
    args = parser.parse_args()
    if args.sheet_id and not re.fullmatch(r"[A-Za-z0-9_-]+", args.sheet_id):
        parser.error("--sheet-id 需要工作表 ID，不能使用完整链接。")
    if args.header_row < 1 or not args.project.strip():
        parser.error("表头行号必须大于 0，项目标识不能为空。")

    try:
        project = args.project.strip()
        if args.plist:
            path = args.plist.resolve(strict=True)
        else:
            directory = args.project_dir.resolve(strict=True) if args.project_dir else Path.cwd()
            path = find_info_plist(directory, project, search_parents=args.project_dir is None)
        values = fetch_config(args.sheet_id, project, args.match_column, args.header_row)
        changed = update_plist(path, values, args.check)
    except (OSError, SyncError, plistlib.InvalidFileException) as error:
        print(f"同步失败。{error}", file=sys.stderr)
        return 1

    if changed:
        action = "待更新" if args.check else "已更新"
        print(f"{action} {'、'.join(changed)}")
    else:
        print("Facebook 配置已与飞书一致。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
