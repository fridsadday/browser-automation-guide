---
name: browser-automation-guide
description: "浏览器自动化原理教材 + 实现指南：讲解 CDP（Chrome DevTools Protocol）原理、如何连接浏览器、读写页面结构，并附完整架构设计和提示词模板，可据此实现一个浏览器表单自动化工具。触发词：'浏览器自动化原理'、'CDP 教程'、'表单自动化'、'怎么控制浏览器'、'网页数据读写'。"
---

# 浏览器自动化原理（教材版）

## 这是什么

**这不是一个现成的软件，是一套教材 + 设计图纸。**

它教你（或教你用的 AI）从零实现一个"浏览器表单自动化工具"：

```
原理 → 架构 → 代码片段 → 提示词 → 自己实现
```

**包本身不能直接运行任何东西**。它的价值是：你按教材做，能做出一个能跑的工具。

## 目录结构

```
browser-automation-guide/
├── SKILL.md                     ← 你正在读的这份
├── README.md                    ← 快速上手
├── 01-教材/
│   ├── 01-CDP是什么.md           CDP 原理、和爬虫/RPA 的区别、边界
│   ├── 02-连接浏览器.md          探测端口、选标签页、WebSocket 收发、超时
│   ├── 03-读页面结构.md          选择器、读表单、判断选中态、等异步加载
│   ├── 04-写入控件.md            写输入框/下拉/选项/富文本、回读验证、文件上传
│   └── 05-多标签与子帧.md        多标签精确选择、iframe 内执行
├── 02-架构/
│   ├── 整体设计.md               五层架构、配置驱动、错误分级、安全边界
│   └── 模块职责.md               每个模块该写什么、实现顺序
├── 03-代码片段/
│   ├── 连接与执行.md             CDP 连接、收发、执行 JS 的完整函数
│   ├── 读页面.md                 各种读页面的 JS 片段
│   └── 写控件.md                 各种写控件的 JS 片段
├── 04-提示词/
│   └── 让AI实现的模板.md         可直接复制给 AI 的提示词
└── 05-演示页/
    └── activity-signup.html      本地演示页（活动报名表）
```

## 怎么用（三步）

### 第一步：读教材（或让 AI 读）

```
把 01-教材/ 下的五章读完
```

五章的顺序不能乱：先懂原理，再谈连接，然后是读、写、多标签。

### 第二步：拿提示词让 AI 实现

打开 `04-提示词/让AI实现的模板.md`，把里面那段提示词**整段复制**发给 AI，并告诉它教材在哪。

AI 会：
1. 读教材
2. 给你模块清单和实现顺序
3. 按顺序写代码

### 第三步：用演示页验收

工具做完后，打开 `05-演示页/activity-signup.html`，跑一遍：

```
① 能列出标签页
② read 能读出表单结构（姓名/电话/部门/兴趣/备注）
③ fill 能填进去
④ 回读和填入的值一致
⑤ 页面看着确实填上了
```

五步都过，就成功了。

## 关键设计约束

实现时必须守住这几条（教材和提示词里都反复强调了）：

| 约束 | 为什么 |
|---|---|
| **必须配置驱动** | 选择器全写在 profile JSON 里，代码不写死任何网站 |
| **写完必须回读** | 静默失败最坑，读回来对不上要报错 |
| **必须装提交熔断** | 拦截 form.submit，确保不会误提交；**用完必须卸掉**，否则用户自己也点不了提交 |
| **必须有目标白名单** | 默认只允许本地演示页和本机地址 |
| **遇到验证码必须停** | 返回 HUMAN_NEEDED，交给人，不尝试绕过 |
| **不隐藏自动化特征** | 不加任何隐藏自动化特征的启动参数 |

## 最常用的三个能力

### 读页面

```javascript
// 执行到页面里，返回结构化数据
() => ({
  title: document.title,
  inputs: Array.prototype.map.call(
    document.querySelectorAll('input[type=text], textarea'),
    function (el) { return { selector: buildSelector(el), value: el.value }; }
  )
})
```

### 写值

```javascript
() => {
  const el = document.querySelector('#name');
  el.focus();
  el.value = '张三';
  el.dispatchEvent(new Event('input', { bubbles: true }));
  el.dispatchEvent(new Event('change', { bubbles: true }));
  return { ok: true, got: el.value };
}
```

### 等元素出现

```javascript
async () => {
  const deadline = Date.now() + 10000;
  while (Date.now() < deadline) {
    if (document.querySelector('#signup')) return { ok: true };
    await new Promise(function (r) { setTimeout(r, 200); });
  }
  return { ok: false, code: 'TIMEOUT' };
}
```

## 常见坑（做的时候一定会遇到）

| 现象 | 原因 | 看哪里 |
|---|---|---|
| 连不上 9333 | 浏览器没带调试端口启动 | `03-代码片段/连接与执行.md` 第 3 节（Start-Browser） |
| 选错标签页 | 依赖"第一个"没精确指定 | 01-教材 2.4、5.2 |
| 写值后读回来是空 | 没派发 input/change 事件 | 01-教材 4.2 |
| 富文本写不进去 | 直接改了 innerHTML | 01-教材 4.5 |
| 找不到元素 | 内容在 iframe 里 | 01-教材 5.3 |
| 读到 0 条 | 页面还在异步加载 | 01-教材 3.7 |

## 边界声明

- 只操作**你有权访问**的页面
- 只做"读 + 写"，**不做提交**（提交必须由人操作）
- 不跳过登录、不处理人机校验、不隐藏自动化特征
- 自动化操作可能违反某些网站的用户协议，后果由使用者承担

## 一句话

**你学会的是"怎么让程序读懂网页、把数据填进去"这项通用能力。**
用它做什么，取决于你自己。
