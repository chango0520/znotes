import siteConfig from '../site.config.json' with { type: 'json' };

export const site = siteConfig.site;
export const base = siteConfig.base;
export const prodBase = siteConfig.prodBase;
export const repo = siteConfig.repo;
export const examplesRef = siteConfig.examplesRef;
export const zigVersion = siteConfig.zigVersion;
export const isPreview = siteConfig.isPreview;
export const phaseLabel = siteConfig.phaseLabel;
export const brandBadge = siteConfig.brandBadge;

export function withBase(route = '/') {
  const cleanBase = base.endsWith('/') ? base : `${base}/`;
  if (!route || route === '/') return cleanBase;
  return `${cleanBase}${route.replace(/^\/+/, '')}`;
}

export const sections = [
  {
    id: 'stdlib',
    label: '标准库实战',
    slug: 'stdlib',
    summary: '错误、分配器、I/O、容器、序列化、文件系统、网络、测试与并发。',
  },
  {
    id: 'advanced',
    label: '工程化与进阶',
    slug: 'advanced',
    summary: 'build.zig 工程架构、comptime 编译期模式、内存布局与结构化并发。',
  },
  {
    id: 'projects',
    label: '项目实战',
    slug: 'projects',
    summary: 'CLI、TCP、HTTP 服务器与 Mini-Pi Agent Harness 四篇系列。',
  },
  {
    id: 'reading',
    label: '经典项目导读',
    slug: 'reading',
    summary: '拆解真实开源 Zig 项目里的工程取舍与可运行模式。',
  },
];

function fileExample(file, extra = {}) {
  return {
    type: 'file',
    path: `examples/src/${file}.zig`,
    cwdLabel: '仓库根目录',
    command: `zig test examples/src/${file}.zig`,
    ...extra,
  };
}

const projectBuildZigDemo = {
  type: 'dir',
  path: 'examples/build_zig_demo',
  cwdLabel: 'examples/build_zig_demo',
  command: 'zig build check test run --summary all -- hello',
};

export const articles = [
  // 快速指南与语言核心
  {
    slug: 'syntax',
    section: 'core',
    taskGroup: 'core',
    category: '快速指南与语言核心',
    label: 'Zig 语法速查',
    blurb: '从切片、错误联合到 comptime，按需查找写法。',
    example: fileExample('syntax'),
  },
  {
    slug: 'stdlib/errors-logging',
    section: 'stdlib',
    taskGroup: 'core',
    category: '快速指南与语言核心',
    label: '错误处理与日志',
    blurb: '错误联合、defer/errdefer 与 std.log 分级输出。',
    example: fileExample('errors_logging'),
  },
  {
    slug: 'advanced/comptime',
    section: 'advanced',
    taskGroup: 'core',
    category: '快速指南与语言核心',
    label: 'comptime 与泛型',
    blurb: '查表生成、泛型容器与结构体反射打印。',
    example: fileExample('comptime'),
  },

  // 内存与数据结构
  {
    slug: 'stdlib/allocators',
    section: 'stdlib',
    taskGroup: 'memory',
    category: '内存与数据结构',
    label: '分配器实战',
    blurb: '比较分配策略，找到适合这批数据的生命周期。',
    example: fileExample('allocators'),
  },
  {
    slug: 'stdlib/containers',
    section: 'stdlib',
    taskGroup: 'memory',
    category: '内存与数据结构',
    label: '常用集合容器',
    blurb: 'ArrayList、HashMap 与 ArrayHashMap 的非托管写法。',
    example: fileExample('containers'),
  },
  {
    slug: 'advanced/binary-layout',
    section: 'advanced',
    taskGroup: 'memory',
    category: '内存与数据结构',
    label: '二进制协议与布局',
    blurb: 'extern/packed struct、字节序与零拷贝解析。',
    example: fileExample('binary_layout'),
  },
  {
    slug: 'memory/lru-cache',
    section: 'stdlib',
    taskGroup: 'memory',
    category: '内存与数据结构',
    label: 'LRU Cache',
    blurb: 'AutoHashMap + 双向链表节点，讲清指针稳定性与所有权。',
    example: fileExample('data_structures'),
  },
  {
    slug: 'stdlib/data-structures',
    section: 'stdlib',
    taskGroup: 'memory',
    category: '内存与数据结构',
    label: '数据结构概览（原合集）',
    blurb: '保留原 URL 与章节锚点，指向 LRU 与有界队列两篇独立文章。',
    example: fileExample('data_structures'),
    isCompatOverview: true,
  },

  // 标准库与系统 I/O
  {
    slug: 'stdlib/mem',
    section: 'stdlib',
    taskGroup: 'stdlib-io',
    category: '标准库与系统 I/O',
    label: 'std.mem 与字符串',
    blurb: '切片查找、分割、拼接与 ASCII 字节操作。',
    example: fileExample('mem'),
  },
  {
    slug: 'stdlib/fmt',
    section: 'stdlib',
    taskGroup: 'stdlib-io',
    category: '标准库与系统 I/O',
    label: 'std.fmt 格式化',
    blurb: '数值解析、格式说明符与自定义 Formatter。',
    example: fileExample('fmt'),
  },
  {
    slug: 'stdlib/json',
    section: 'stdlib',
    taskGroup: 'stdlib-io',
    category: '标准库与系统 I/O',
    label: 'std.json 序列化',
    blurb: '结构体映射、动态 Value 与流式序列化。',
    example: fileExample('json'),
  },
  {
    slug: 'stdlib/io',
    section: 'stdlib',
    taskGroup: 'stdlib-io',
    category: '标准库与系统 I/O',
    label: 'std.Io 与缓冲流',
    blurb: 'stdout 缓冲、内存流与文件读写。',
    example: fileExample('io'),
  },
  {
    slug: 'stdlib/fs',
    section: 'stdlib',
    taskGroup: 'stdlib-io',
    category: '标准库与系统 I/O',
    label: '文件系统与原子写入',
    blurb: 'Io.Dir 遍历、路径操作与安全原子替换。',
    example: fileExample('fs'),
  },
  {
    slug: 'stdlib/process',
    section: 'stdlib',
    taskGroup: 'stdlib-io',
    category: '标准库与系统 I/O',
    label: 'std.process 子进程',
    blurb: '命令行参数、环境变量与子进程管道。',
    example: fileExample('process'),
  },

  // 并发与网络
  {
    slug: 'advanced/std-io-concurrency',
    section: 'advanced',
    taskGroup: 'concurrency',
    category: '并发与网络',
    label: 'std.Io 结构化并发',
    blurb: 'io.async、Io.Group、Io.Select 与取消模型。',
    example: fileExample('io_concurrency'),
  },
  {
    slug: 'stdlib/concurrency',
    section: 'stdlib',
    taskGroup: 'concurrency',
    category: '并发与网络',
    label: '线程、锁与条件变量',
    blurb: 'std.Thread、atomic、Io.Mutex 与 Io.Condition 原语。',
    example: fileExample('concurrency'),
  },
  {
    slug: 'concurrency/bounded-queue',
    section: 'stdlib',
    taskGroup: 'concurrency',
    category: '并发与网络',
    label: '有界任务队列',
    blurb: '环形缓冲区、优雅排空与取消/关闭语义区分。',
    example: fileExample('data_structures'),
  },
  {
    slug: 'concurrency/thread-pool',
    section: 'stdlib',
    taskGroup: 'concurrency',
    category: '并发与网络',
    label: '固定线程池',
    blurb: 'Task 适配器、退出路径、错误回传与生命周期契约。',
    example: fileExample('concurrency'),
  },
  {
    slug: 'stdlib/net',
    section: 'stdlib',
    taskGroup: 'concurrency',
    category: '并发与网络',
    label: 'std.Io.net 网络',
    blurb: 'TCP 流、UDP 数据报与地址解析。',
    example: fileExample('net'),
  },
  {
    slug: 'stdlib/http-client',
    section: 'stdlib',
    taskGroup: 'concurrency',
    category: '并发与网络',
    label: 'std.http.Client',
    blurb: '发请求、sendBodyComplete 与流式读响应。',
    example: fileExample('http_client'),
  },

  // 工程实践
  {
    slug: 'advanced/build-zig',
    section: 'advanced',
    taskGroup: 'engineering',
    category: '工程实践',
    label: 'build.zig 专题',
    blurb: 'DAG 心智模型、项目骨架与多模块模板。',
    example: projectBuildZigDemo,
  },
  {
    slug: 'engineering/packages',
    section: 'advanced',
    taskGroup: 'engineering',
    category: '工程实践',
    label: 'Zig 包管理',
    blurb: 'zig fetch、build.zig.zon 与懒加载依赖挂载。',
    example: projectBuildZigDemo,
  },
  {
    slug: 'systems/c-interop',
    section: 'advanced',
    taskGroup: 'engineering',
    category: '工程实践',
    label: 'C 互操作与 translate-c',
    blurb: 'extern fn、混编 C 源码、系统库与头文件翻译。',
    example: projectBuildZigDemo,
  },
  {
    slug: 'stdlib/config',
    section: 'stdlib',
    taskGroup: 'engineering',
    category: '工程实践',
    label: '配置管理实战',
    blurb: '默认值、JSON 与环境变量分层合并。',
    example: fileExample('config'),
  },
  {
    slug: 'stdlib/testing',
    section: 'stdlib',
    taskGroup: 'engineering',
    category: '工程实践',
    label: '测试进阶',
    blurb: '表驱动、临时目录、内存流与分配失败注入。',
    example: fileExample('testing'),
  },

  // 项目实战
  {
    slug: 'projects/minigrep',
    section: 'projects',
    taskGroup: 'projects',
    category: '项目实战',
    label: 'minigrep CLI',
    blurb: '命令行分层设计与可测试核心逻辑。',
    example: fileExample('minigrep'),
  },
  {
    slug: 'projects/tcp-echo',
    section: 'projects',
    taskGroup: 'projects',
    category: '项目实战',
    label: 'TCP Echo 服务',
    blurb: '协议层与传输层解耦的回声服务。',
    example: fileExample('tcp_echo'),
  },
  {
    slug: 'projects/http-server',
    section: 'projects',
    taskGroup: 'projects',
    category: '项目实战',
    label: '迷你 HTTP 服务器',
    blurb: '请求解析、路由与协议层内存单测。',
    example: fileExample('http_server'),
  },
  {
    slug: 'projects/http-server-prod',
    section: 'projects',
    taskGroup: 'projects',
    category: '项目实战',
    label: '生产化 HTTP 服务器',
    blurb: '超时、背压、静态文件安全与优雅关闭。',
    example: fileExample('http_server_prod'),
  },
  {
    slug: 'projects/mini-pi-core',
    section: 'projects',
    taskGroup: 'projects',
    subGroup: 'mini-pi',
    category: '项目实战',
    label: '（一）核心循环',
    blurb: '跟着一条消息走完 Agent Loop，用 Mock 验证多轮调用。',
    example: fileExample('mini_pi'),
  },
  {
    slug: 'projects/mini-pi-sse',
    section: 'projects',
    taskGroup: 'projects',
    subGroup: 'mini-pi',
    category: '项目实战',
    label: '（二）SSE 与工具',
    blurb: '流式 HTTP/SSE 客户端与工具权限沙箱。',
    example: fileExample('mini_pi'),
  },
  {
    slug: 'projects/mini-pi-session',
    section: 'projects',
    taskGroup: 'projects',
    subGroup: 'mini-pi',
    category: '项目实战',
    label: '（三）会话持久化',
    blurb: 'JSONL 尾行容错与本地 SSE 端到端联调。',
    example: fileExample('mini_pi'),
  },
  {
    slug: 'projects/mini-pi-cli',
    section: 'projects',
    taskGroup: 'projects',
    subGroup: 'mini-pi',
    category: '项目实战',
    label: '（四）交互式 CLI',
    blurb: '轻量 ANSI 渲染、确认器与双 Arena REPL。',
    example: fileExample('mini_pi'),
  },

  // 源码导读
  {
    slug: 'reading/zine',
    section: 'reading',
    taskGroup: 'reading',
    category: '源码导读',
    label: 'Zine 源码导读',
    blurb: '驻留表、packed 组合键与任务 Arena 复用。',
    example: fileExample('zine_patterns'),
  },
];

export const taskGroups = [
  { id: 'core', label: '快速指南与语言核心' },
  { id: 'memory', label: '内存与数据结构' },
  { id: 'stdlib-io', label: '标准库与系统 I/O' },
  { id: 'concurrency', label: '并发与网络' },
  { id: 'engineering', label: '工程实践' },
  { id: 'projects', label: '项目实战' },
  { id: 'reading', label: '源码导读' },
];

export const readingRoutes = [
  {
    id: 'quick',
    tag: '快速查用',
    title: '写代码随手查',
    blurb: '从语法速查、缓冲流到 CLI 小工具，先跑起来再抠细节。',
    icon: 'M8 6l-6 6 6 6M16 6l6 6-6 6M14 3l-4 18',
    steps: [
      { slug: 'syntax', label: '语法速查' },
      { slug: 'stdlib/io', label: 'std.Io' },
      { slug: 'projects/minigrep', label: 'minigrep' },
    ],
  },
  {
    id: 'engineering',
    tag: '工程实践',
    title: '搭项目与网络服务',
    blurb: '理清构建、测试、网络与 HTTP 服务器，核心逻辑零外部依赖可测。',
    icon: 'M3 4h18v16H3zM7 9l3 3-3 3m6 0h4',
    steps: [
      { slug: 'advanced/build-zig', label: 'build.zig' },
      { slug: 'stdlib/testing', label: '测试进阶' },
      { slug: 'stdlib/net', label: '网络' },
      { slug: 'projects/http-server', label: 'HTTP 服务' },
    ],
  },
  {
    id: 'internals',
    tag: '深入机制',
    title: '内存布局与源码',
    blurb: '按生命周期选分配器，看懂 LRU、二进制协议与开源项目取舍。',
    icon: 'M3 5h18v14H3zM7 9v6m5-6v6m5-6v6M7 2v3m5-3v3m5-3v3M7 19v3m5-3v3m5-3v3',
    steps: [
      { slug: 'stdlib/allocators', label: '分配器' },
      { slug: 'memory/lru-cache', label: 'LRU Cache' },
      { slug: 'advanced/binary-layout', label: '二进制布局' },
      { slug: 'reading/zine', label: 'Zine 导读' },
    ],
  },
];

export const sectionPages = sections.map((s) => ({
  slug: s.slug,
  category: s.label,
  label: s.label,
  blurb: s.summary,
  isSection: true,
}));

export function findArticleBySlug(slug) {
  return articles.find((a) => a.slug === slug);
}

export function findSectionBySlug(slug) {
  return sectionPages.find((s) => s.slug === slug);
}

export function exampleGithubUrl(example) {
  const verb = example.type === 'dir' ? 'tree' : 'blob';
  return `${repo}/${verb}/${examplesRef}/${example.path}`;
}

export function buildSidebar() {
  const sidebar = taskGroups.map((group) => {
    const groupArticles = articles.filter((a) => a.taskGroup === group.id);
    if (group.id === 'projects') {
      const standalone = groupArticles
        .filter((a) => !a.subGroup)
        .map((a) => ({ slug: a.slug, label: a.label }));
      const miniPi = groupArticles
        .filter((a) => a.subGroup === 'mini-pi')
        .map((a) => ({ slug: a.slug, label: a.label }));
      return {
        label: group.label,
        items: [
          ...standalone,
          { label: 'Mini-Pi Agent 系列', collapsed: true, items: miniPi },
        ],
      };
    }
    return {
      label: group.label,
      items: groupArticles.map((a) => ({ slug: a.slug, label: a.label })),
    };
  });

  sidebar.push({
    label: '历史分区入口',
    collapsed: true,
    items: sectionPages.map((s) => ({ slug: s.slug, label: s.label })),
  });

  if (isPreview) {
    sidebar.push({ label: '回到正式站 ↗', link: `${site}${prodBase}` });
  }
  return sidebar;
}
