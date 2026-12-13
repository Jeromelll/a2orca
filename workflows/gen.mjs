#!/usr/bin/env node
// 生成两个 Automator 快捷动作（工作流）到 dist/：
//   Orca - 提问  ：选中文字经 stdin 交给 a2orca send
//   Orca - 送文件：Finder 里选中的文件逐个 --file 交给 a2orca send
// 结构照抄 ~/Library/Services/Claude - ask.workflow / Claude - send.workflow。
//
// 用法：node workflows/gen.mjs [--out <目录>]（默认 <仓库>/dist）

import { randomUUID } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, "..");

const PATH_LINE =
  'export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"';
const GUARD_LINE = [
  'A="$HOME/.local/bin/a2orca"',
  'if [ ! -x "$A" ]; then /usr/bin/osascript -e \'display notification "先跑 workflows/install.sh 建好 ~/.local/bin/a2orca" with title "Orca 服务没装好"\'; exit 0; fi',
].join("\n");

const ASK_SOURCE_APP = String.raw`--source-app "$(/usr/bin/lsappinfo info -only name $(/usr/bin/lsappinfo front) 2>/dev/null | sed -n 's/.*="\(.*\)"/\1/p')"`;

const ASK_SCRIPT = [
  PATH_LINE,
  GUARD_LINE,
  `exec "$A" send ${ASK_SOURCE_APP}`,
].join("\n");

// 文件服务用参数传入（inputMethod = 1），最多 32 个，和 Claude 的 send 一致。
const SEND_SCRIPT = [
  PATH_LINE,
  GUARD_LINE,
  'n=0; args=()',
  'for f in "$@"; do',
  '  if [ -e "$f" ]; then args+=(--file "$f"); n=$((n+1)); fi',
  '  if [ "$n" -ge 32 ]; then break; fi',
  "done",
  'if [ "$n" -eq 0 ]; then exit 0; fi',
  'exec "$A" send "${args[@]}"',
].join("\n");

function xmlEscape(text) {
  return String(text)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;");
}

function infoPlist({ sendTypes, fileTypes, menuTitle }) {
  const typeKey = fileTypes ? "NSSendFileTypes" : "NSSendTypes";
  const typeValue = (fileTypes || sendTypes)[0];
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>NSServices</key>
	<array>
		<dict>
			<key>NSBackgroundColorName</key>
			<string>background</string>
			<key>NSIconName</key>
			<string>NSActionTemplate</string>
			<key>NSMenuItem</key>
			<dict>
				<key>default</key>
				<string>${xmlEscape(menuTitle)}</string>
			</dict>
			<key>NSMessage</key>
			<string>runWorkflowAsService</string>
			<key>${typeKey}</key>
			<array>
				<string>${typeValue}</string>
			</array>
		</dict>
	</array>
</dict>
</plist>
`;
}

function argumentsDict(inputMethod) {
  const args = [
    ["0", "inputMethod", "integer", String(inputMethod)],
    ["1", "CheckedForUserDefaultShell", "boolean", null],
    ["2", "source", "string", ""],
    ["3", "COMMAND_STRING", "string", ""],
    ["4", "shell", "string", "/bin/sh"],
  ];
  const body = args
    .map(([key, name, type, value]) => {
      let valueXml;
      if (type === "integer") valueXml = `<integer>${value}</integer>`;
      else if (type === "boolean") valueXml = "<false/>";
      else valueXml = `<string>${xmlEscape(value)}</string>`;
      return `\t\t\t\t\t<key>${key}</key>
\t\t\t\t\t<dict>
\t\t\t\t\t\t<key>default value</key>
\t\t\t\t\t\t${valueXml}
\t\t\t\t\t\t<key>name</key>
\t\t\t\t\t\t<string>${name}</string>
\t\t\t\t\t\t<key>required</key>
\t\t\t\t\t\t<string>0</string>
\t\t\t\t\t\t<key>type</key>
\t\t\t\t\t\t<string>0</string>
\t\t\t\t\t\t<key>uuid</key>
\t\t\t\t\t\t<string>${key}</string>
\t\t\t\t\t</dict>`;
    })
    .join("\n");
  return body;
}

function workflowDocument({ script, inputMethod, inputType, presentationMode }) {
  const uuid = () => randomUUID().toUpperCase();
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AMApplicationBuild</key>
	<string>534</string>
	<key>AMApplicationVersion</key>
	<string>2.10</string>
	<key>AMDocumentVersion</key>
	<string>2</string>
	<key>actions</key>
	<array>
		<dict>
			<key>action</key>
			<dict>
				<key>AMAccepts</key>
				<dict>
					<key>Container</key>
					<string>List</string>
					<key>Optional</key>
					<true/>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>AMActionVersion</key>
				<string>2.0.3</string>
				<key>AMApplication</key>
				<array>
					<string>Automator</string>
				</array>
				<key>AMParameterProperties</key>
				<dict>
					<key>COMMAND_STRING</key>
					<dict/>
					<key>CheckedForUserDefaultShell</key>
					<dict/>
					<key>inputMethod</key>
					<dict/>
					<key>shell</key>
					<dict/>
					<key>source</key>
					<dict/>
				</dict>
				<key>AMProvides</key>
				<dict>
					<key>Container</key>
					<string>List</string>
					<key>Optional</key>
					<true/>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>ActionBundlePath</key>
				<string>/System/Library/Automator/Run Shell Script.action</string>
				<key>ActionName</key>
				<string>Run Shell Script</string>
				<key>ActionParameters</key>
				<dict>
					<key>COMMAND_STRING</key>
					<string>${xmlEscape(script)}</string>
					<key>CheckedForUserDefaultShell</key>
					<true/>
					<key>inputMethod</key>
					<integer>${inputMethod}</integer>
					<key>shell</key>
					<string>/bin/zsh</string>
					<key>source</key>
					<string></string>
				</dict>
				<key>BundleIdentifier</key>
				<string>com.apple.RunShellScript</string>
				<key>CFBundleVersion</key>
				<string>2.0.3</string>
				<key>CanShowSelectedItemsWhenRun</key>
				<false/>
				<key>CanShowWhenRun</key>
				<true/>
				<key>Category</key>
				<array>
					<string>AMCategoryUtilities</string>
				</array>
				<key>Class Name</key>
				<string>RunShellScriptAction</string>
				<key>InputUUID</key>
				<string>${uuid()}</string>
				<key>Keywords</key>
				<array>
					<string>Shell</string>
					<string>Script</string>
					<string>Command</string>
					<string>Run</string>
					<string>Unix</string>
				</array>
				<key>OutputUUID</key>
				<string>${uuid()}</string>
				<key>UUID</key>
				<string>${uuid()}</string>
				<key>UnlocalizedApplications</key>
				<array>
					<string>Automator</string>
				</array>
				<key>arguments</key>
				<dict>
${argumentsDict(inputMethod)}
				</dict>
				<key>conversionLabel</key>
				<integer>0</integer>
				<key>isViewVisible</key>
				<integer>1</integer>
				<key>location</key>
				<string>309.000000:305.000000</string>
				<key>nibPath</key>
				<string>/System/Library/Automator/Run Shell Script.action/Contents/Resources/Base.lproj/main.nib</string>
			</dict>
			<key>isViewVisible</key>
			<integer>1</integer>
		</dict>
	</array>
	<key>connectors</key>
	<dict/>
	<key>workflowMetaData</key>
	<dict>
		<key>applicationBundleIDsByPath</key>
		<dict/>
		<key>applicationPaths</key>
		<array/>
		<key>inputTypeIdentifier</key>
		<string>${inputType}</string>
		<key>outputTypeIdentifier</key>
		<string>com.apple.Automator.nothing</string>
		<key>presentationMode</key>
		<integer>${presentationMode}</integer>
		<key>processesInput</key>
		<false/>
		<key>serviceInputTypeIdentifier</key>
		<string>${inputType}</string>
		<key>serviceOutputTypeIdentifier</key>
		<string>com.apple.Automator.nothing</string>
		<key>serviceProcessesInput</key>
		<false/>
		<key>systemImageName</key>
		<string>NSActionTemplate</string>
		<key>useAutomaticInputType</key>
		<false/>
		<key>workflowTypeIdentifier</key>
		<string>com.apple.Automator.servicesMenu</string>
	</dict>
</dict>
</plist>
`;
}

function writeWorkflow(outDir, name, info, doc) {
  const dir = path.join(outDir, `${name}.workflow`);
  fs.mkdirSync(path.join(dir, "Contents"), { recursive: true });
  fs.writeFileSync(path.join(dir, "Contents", "Info.plist"), info);
  fs.writeFileSync(path.join(dir, "Contents", "document.wflow"), doc);
  return dir;
}

function parseArgs(argv) {
  let out = path.join(ROOT, "dist");
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--out") {
      const value = argv[i + 1];
      if (!value) throw new Error("--out 需要一个目录");
      out = path.resolve(value);
      i += 1;
    } else if (argv[i] === "--help" || argv[i] === "-h") {
      process.stdout.write("用法：node workflows/gen.mjs [--out <目录>]\n");
      process.exit(0);
    } else {
      throw new Error(`不认识的参数：${argv[i]}`);
    }
  }
  return { out };
}

const { out } = parseArgs(process.argv.slice(2));

const askDir = writeWorkflow(
  out,
  "Orca - 提问",
  infoPlist({ sendTypes: ["public.utf8-plain-text"], menuTitle: "向 Orca 提问" }),
  workflowDocument({
    script: ASK_SCRIPT,
    inputMethod: 0,
    inputType: "com.apple.Automator.text",
    presentationMode: 11,
  })
);

const sendDir = writeWorkflow(
  out,
  "Orca - 送文件",
  infoPlist({ fileTypes: ["public.item"], menuTitle: "发送到 Orca" }),
  workflowDocument({
    script: SEND_SCRIPT,
    inputMethod: 1,
    inputType: "com.apple.Automator.fileSystemObject",
    presentationMode: 15,
  })
);

process.stdout.write(`${askDir}\n${sendDir}\n`);
