---
name: homework-assistant
description: "学习通作业技能包：在本机 Edge 浏览器里打开学习通/超星的课程作业，读取题目与选项，按你算出的答案填写；只做课程作业，只填不提交，不碰考试，不碰验证码。触发词：'作业小助手'、'看看我的作业'、'帮我做作业'、'自动进作业'、'读一下这份作业'、'填答案'。"
---

# 学习通作业技能包（本机浏览器版）

一句话：**我不是软件，我是一套指令 + 一个脚本。** 脚本负责"看页面、点选项、填字"，你（豆包）负责"读题、算答案"。

- 脚本：本技能包目录下的 `scripts\hw.ps1`（纯文本，七个命令：`check / launch / open / read / fill / scan / scan-status`）
- **只做学习通课程作业**：永不点"保存/提交/交卷"，不碰考试，遇到登录或验证码就停手
- 没有通用的点击、执行 JS 入口；`scan` 只读页面，用来遍历所有课程的未交作业

---

## 0. 每次任务开始，按顺序做这三件事

### 0.1 找到脚本位置

用你的文件工具找到本技能包里 `scripts\hw.ps1` 的**绝对路径**，记成 `<HW>`。

找不到就停下来问用户"技能包解压到哪个目录了"——**不要扫整个 C 盘**（太慢）。

### 0.2 环境体检

```
powershell -NoProfile -ExecutionPolicy Bypass -File <HW> check
```

期望：`{"ok":true,"edge_ok":true,"lang_mode":"FullLanguage"}`

| 输出 | 含义 | 你该做什么 |
|---|---|---|
| `exit 0` + `edge_ok:true` | 通过 | 继续 |
| `exit 10` / `EDGE_MISSING` | 没装 Edge | 告诉用户检查 Edge（Win10/11 自带） |
| `exit 10` / `CONSTRAINED_LANGUAGE` | PowerShell 被安全策略锁 | 告知无法运行，停止 |

> ⚠️ **三个必踩的坑（写死在这里，不要凭经验改）**：
> 1. **必须带 `-ExecutionPolicy Bypass`** —— Windows 默认策略会拒跑脚本
> 2. **脚本路径不要加引号**（除非含空格）—— 加引号在某些 shell 里会被当字符串
> 3. **脚本必须是 UTF-8 带 BOM**（文件头 `EF BB BF`）—— Windows PowerShell 5.1 读无 BOM 的 UTF-8 会把中文注释按 GBK 解，直接报一堆语法错。如果你自己另存过脚本，务必确认编码

### 0.3 打开浏览器

```
powershell -NoProfile -ExecutionPolicy Bypass -File <HW> launch
```

| 输出 | 含义 | 你该做什么 |
|---|---|---|
| `ok:true` | 浏览器就绪 | 继续 |
| `exit 30` / `NEED_LOGIN` | 学习通没登录 | **停手**，让用户："请到那个 Edge 窗口扫码登录，登录完告诉我" |

---

## 1. 进入作业（全自动，一条命令）

```
powershell -NoProfile -ExecutionPolicy Bypass -File <HW> open -Course <课程名关键字>
```

它会自动走完四步：课程列表 → 点课程卡 → 点"作业"页签 → 进入第一份未交作业。

| 参数 | 说明 |
|---|---|
| `-Course` | 课程名关键字（比如"劳动就业法律"）。**不填就选第一个课程** |
| `-Index` | 第几份作业，从 0 开始（0 = 第一份未交） |

成功返回：

```json
{"ok":true,"course":"大学生劳动就业法律导航","homework":"作业 未交 剩余111小时",
 "questions":22,"url":"...work/dowork...","steps":["点课程卡","点作业页签","进入作业列表","进入作业"]}
```

| 输出 | 含义 | 你该做什么 |
|---|---|---|
| `ok:true` + `questions>0` | 已进入作答页 | 继续第 2 步 |
| `NO_COURSE` | 课程列表是空的 | 让用户确认已登录、已选课 |
| `COURSE_CLICK_FAILED` | 点不到那门课 | 让用户给准确课程名 |
| `NO_WORK_LIST` | 这门课没有作业，或页面没加载完 | 让用户确认课名，或换一门课 |
| `NO_HOMEWORK` | 作业列表是空的 | 这门课没有待做作业，换课 |
| `NOT_ANSWER_PAGE` | 跳进去但读不到题 | 可能被锁（章节任务点未达标），让用户手动看看 |

> 如果返回 `reused:true`，说明浏览器已经停在这份作业的作答页，直接复用了，不用重复导航。

---

## 1.5 全课程遍历（先找未交作业）

用户说“看看还有哪些作业没交 / 帮我找一下学习通未完成作业 / 遍历一下作业”时用这个。

### 第一步：启动扫描

```
powershell -NoProfile -ExecutionPolicy Bypass -File <HW> scan
```

它只启动后台扫描，几秒就返回，不占用你这条命令：

```json
{"ok":true,"started":true,"running":true,"status_file":"...\\state\\scan.json","message":"扫描已启动，请每隔 10–30 秒用 scan-status 查进度"}
```

### 第二步：查进度（每 10–30 秒一次，不要重复调 scan）

```
powershell -NoProfile -ExecutionPolicy Bypass -File <HW> scan-status
```

返回里看这几个字段：

| 字段 | 说明 |
|---|---|
| `running` | `true` = 还在翻，继续等；`false` = 结束了，看 `items` |
| `done` / `total` | 已翻完几门 / 总共几门 |
| `message` | 现在扫到哪门课，或出错/需要人处理的原因 |
| `items` | 未交作业清单：`course` 课程、`title` 作业名、`status` 状态、`url` 作答地址 |
| `failed` | 没扫成功的课程（名字和原因），单独告诉用户，不要假装扫全了 |

- `running:false` + `ok:true`：把 `items` 按「课程 \| 作业 \| 状态」列成表给用户；如果用户要接着写某一份，用 `<HW> launch -Url <那条 url>` 打开，再 `read` / `fill`。
- `code` 是 `NEED_LOGIN`：让用户去 Edge 窗口扫码登录，登录完重新 `scan`。
- `code` 是 `CAPTCHA`：让用户自己在 Edge 窗口完成人机验证，完成后再 `scan`。
- `ok:false` 且 `code` 是 `SCAN_ERROR` / `SCAN_DIED`：把 `message` 原文告诉用户，最多重新 `scan` 一次。

> 只扫学习通课程作业，不扫考试。清单里的“未交/未完成”不代表现在还能作答——可能已经过截止时间或课程已结束，需要用户点进去确认。

---

## 2. 读题

```
powershell -NoProfile -ExecutionPolicy Bypass -File <HW> read -Out <临时目录>\hw-q.json
```

返回 `{"ok":true,"total":22,"file":"...hw-q.json"}`，题目明细在文件里：

```json
{"total":22,"questions":[
  {"id":"q1","n":1,"type":"单选题","stem":"题干...","options":[{"letter":"A","body":"..."}],"textareas":[]},
  {"id":"q7","n":7,"type":"填空题","stem":"...","options":[],"textareas":[{"id":"...","val":""}]}
]}
```

- 每题都有 `id`（形如 `q1`）——**后面填答案必须用它**，绝不能用序号
- 已在本页时可以先 `read` 一次确认题数，再决定要不要 `open`

---

## 3. 答题（你来算）

| 题型 | 答案格式 | 例子 |
|---|---|---|
| 单选题 | 一个字母 | `"A"` |
| 多选题 | 字母连写 | `"ABD"` |
| 判断题 | "对/错"对应字母 | `"A"` |
| 填空题 | 要填的文字 | `"张三"` |
| 简答题 | 要点，≤80 字 | `"1.xx 2.yy"` |

**每题都给一个把握程度（0-1）**：

- ≥ 0.8 → 正常填
- < 0.8 → 也填，但**最后必须单独列出来**告诉用户"这几题我不确定，建议自己看一眼"

答案文件格式（UTF-8）：

```json
[{"id":"q1","ans":"A"},{"id":"q2","ans":"B"},{"id":"q7","ans":"张三"}]
```

---

## 4. 填入

```
powershell -NoProfile -ExecutionPolicy Bypass -File <HW> fill -In <临时目录>\hw-a.json
```

返回 `{"ok":true,"filled":22,"bad":[]}`

`bad` 里的失败原因及处理：

| why | 含义 | 处理 |
|---|---|---|
| `question-not-found` | 页面变了、题号对不上 | 重新 `read` 一次再填 |
| `choice-mismatch` | 选项字母对不上（`got`/`want` 会写出来） | 该题重答，只补这一题 |
| `no-input-and-no-option` | 这题没有可填控件 | 跳过，告诉用户 |

---

## 5. 收尾（硬红线）

**填完就停。** 必须明确告诉用户：

> 已填好 X/Y 题，**我不会点保存也不会点提交**。
> 请到那个 Edge 窗口逐题检查，确认后**你自己点「暂时保存」**。
> 这几题我不太确定：[列出把握 < 0.8 的题]

**绝对禁止**：自己点保存、点提交、点交卷。

---

## 6. 错误码对照表

| exit | code | 含义 | 你该做什么 |
|---|---|---|---|
| 0 | OK | 成功 | 继续 |
| 10 | EDGE_MISSING / CONSTRAINED_LANGUAGE / PORT_TIMEOUT | 环境问题 | 按 0.2 表处理 |
| 30 | NEED_LOGIN / CAPTCHA | 要人操作 | 停手等用户，不要尝试绕过 |
| 50 | 其它 | 内部错误 | 把 `detail` 原文给用户看，最多重试 2 次 |

---

## 7. 交互规范

- 只在两个时机说话：开始前、填完后。中间不要每道题都汇报
- 汇报三行内：题数、成功数、需复查题号

---

## 8. 边界（务必向用户声明）

- 仅限**本人账号、本人电脑**
- **只做课程作业**：禁止用于任何考试（含四六级/考研/法考/公务员、校内考试、有监考/人脸/切屏检测的考试）
- 只做"作答 + 让你自己保存/提交"，脚本不代保存、不代提交
- 遇到登录页或验证码一律停手，等用户自己处理；不绕过、不破解
- 校内作业自动化可能违反学校规定，后果由使用者承担

---

## 附：完整流程速查

```
1) <HW> check                       环境体检
2) <HW> launch                      开浏览器（可能要求登录）
3) <HW> scan                        启动全课程遍历（找未交作业）
   <HW> scan-status                 每 10–30 秒查一次，直到 running=false
   （或）<HW> open -Course 课程名     直接进某门课的第一份未交作业
4) <HW> read -Out q.json            读题
5) （你读 q.json → 算答案 → 写 a.json）
6) <HW> fill -In a.json             填入
7) 告诉用户：填了多少、哪几题要复查、让用户自己保存
```

只提供以上七个命令（`check / launch / open / read / fill / scan / scan-status`），没有通用的点击或执行 JS 入口。
