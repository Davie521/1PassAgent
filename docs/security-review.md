# 0.1.16-local 自动登录复核

普通 `fill` 与允许提交的 `login` 使用不同的任务类型。网页识别、凭据使用和登录结果核对由同一个 Broker 完成。完整的信任边界见[安全说明](../SECURITY.md)。

| 控制 | 验证证据 | 限制 |
|---|---|---|
| 默认关闭，只有独立服务任务可提交 | WebsiteLoginTests 验证缺失同意标志、旧组件、未配置、来源不符和拒绝 | 无法替代本人授权或阻止同一用户下拥有执行权限的恶意程序 |
| 按来源唯一匹配，按条目 ID 读取 | 零或多个候选只查目录，成功时只取一次模拟验证码 | 盘点主域不能用于匹配登录子域。遇到重定向后须重新核实实际来源 |
| 提交前后检查 | AutomaticFormTests 覆盖按钮、目标与方法变化、错误验证码用途和页面自行提交 | 只处理明确的 HTTPS 同源 POST 登录。无法判定所有动态页面的服务器端行为 |
| 结果与会话 | 本机 HTTPS 站点、真实 Chrome 与 OpenCLI 核对最终账号，检查模拟标记 | 会话复用与从未登录状态完成认证要分别验收。需要本人参与的认证不算无人值守通过 |

后续优先验证受控测试身份的真实服务账户兼容性。不同登录来源、原生 Passkey、图形验证码以及站点单独触发的登录确认，均须保留明确的停止条件。不导出 Cookie，不把个人站点、账号清单或实际调用日志用作回归样本。

---

# 0.1.15-local 审查修复记录

本轮以 0.1.14-local 的本地工作树为基线。上一轮的九个复现用例已纳入 Tests/RegressionTests/ReviewTests.swift。以下验证只涉及本机合成数据。性能数据与测试范围见[测评结果](evaluation.md)。

| 审查发现 | 当前实现 | 验证与剩余边界 |
|---|---|---|
| P1 单次命令在实际交付前结束 | Commands、TaskClient 将任务延续至浏览器操作结束或进程启动，交付前重验任务。结束和停止互不冒充 | 在浏览器最终复核期间停止，未发生填写。另测结束后停止及停止后结束。已发送内容无法撤回 |
| P1 旧任务沿用新的服务身份 | TaskRecord 在创建时保存本机配置和 CLI 配置目录取值的摘要，TaskClient 与 Broker 比对绑定 | 验证首读前更换服务账户、空闲重启、库别名改绑、配置目录改变和旧记录。无关配置变化也可能需要重建任务 |
| P1 免交互限制在嵌套调用中丢失 | TaskClient.checkExecution 根据实际读取身份确定限制。Commands 传递并检查免交互标志，禁止嵌套写入和加入个人任务 | 显式和自动选用服务账户均有测试。恶意程序可以移除环境标记 |
| P1 指定条目可向跨来源表单填写 | Commands 在读取前拒绝，LoginPage 在交付前防御性复核。仅检查时仍可得知目标 | WebKit 跨域与 Chrome 跨端口均在读取前停止。受信页面自身仍可读值及提交 |
| P1 Unicode 原值漏遮盖 | StreamMasker 用 UTF-8 字节去重并按首字节分组，两路输出各自维护未完成匹配 | 测试规范等价的两种编码、两种顺序和逐字节输入。无法保证任意变形均可识别 |
| P2 验证码页被误认作登录成功 | PageScripts 分离可见验证步骤与可填写字段。普通检查可返回 `challenge` | 验证空、已填、禁用、只读、分格以及数字输入框，真实 Chrome 测试站也覆盖 |
| P2 改密收尾提示误报 | JobRunner 分开报告已确认的修改和待启用字段清理情况 | FakeOp 覆盖清理成功后回执丢失、回执仍有字段、单独放弃及启用密码，无自动重试 |
| P2 新建任务重复遍历历史 | TaskStore 在准入锁内单次扫描，只完整解码活动任务，合并停止记录查询 | 验证历史清理、活动任务记录无法识别时拒绝、协作互斥与并发停止。扫描仍为线性时间 |

附加防护与优化如下。

- ProgramIdentity 绑定实际接收文件并在启动前复核，拒绝组写和其他用户可写的程序。RecipientTests 覆盖权限、软链接、文件替换和内容变化，仍须信任解释器参数及依赖。
- 专用验证码流程由 Broker 直接探测，保留独立检查和发送前复核。两个页面分别检查再填写的成功路径共 16 次回环请求。按身份与解析后的库编号合并同条目字段，保持原始任务范围和字段类型核对。
- CLI 返回数据超过 8 MiB 时不使用截断结果，消息超过 1 MiB 时返回小型错误帧。不能确认的写入仍按未知处理。大型目录暂不分页，必要时分库盘点。

---

# 0.1.14-local 防御性审查记录（历史）

检查对象为 main 上 f8d6cdd 之后的本地工作树，含交接时已有的本地功能。检查范围限本仓库和隔离测试环境。没有使用真实 1Password 账户、钥匙串令牌、私人审核数据或在线目标。风险级别按可信 Mac 上一次错误的后果和触发条件评估，无线上利用或实际泄露的推断。

## 已处理的问题

下表中“已验证”均指合成数据。代码位置为仓库内相对路径，核心模块位于 Sources/PassAgentCore，测试位于 Tests/RegressionTests。测试名列出可定位的主要用例。

| 风险与依据 | 位置及影响 | 处理方式 | 回归与状态 |
|---|---|---|---|
| 高。原批量结果没有字段类型，无法判定任意标签下的 OTP 字段 | JobRunner.values、SecretReference、ItemDocument、KeychainHelper/main.swift。影响普通 exec 的交付决策。没有证据表明真实 CLI 已输出过种子 | 运行时强制按条目读取，检查字段类型、URI 和引用语法。新 helper 拒绝无类型 inject。保留批量规划的既有单测。代价是多条目调用增加，Broker 接触整条记录 | HardeningTests.testTypedExecRejectsOTPByArbitraryLabelAndID、AcceptanceTests.test09、RulesTests.testReadingItems，已验证。真实 CLI 格式待验 |
| 高。旧策略或过期任务可能延续至交付 | Broker.handle、interruption、work，JobRunner.call，TaskClient.checkDelivery。旧 Broker 保留启动时配置，原来仅在入队和空闲时检查期限 | 每次调用前与返回敏感值前核对任务、停止记录及当前配置，在等待中检查到期。手动任务在客户端交付前复查。已发出的写入不因其他任务拒绝而中断 | HardeningTests.testPolicyChangeDuringReadPreventsDelivery、testExpiredTaskWhileWaitingCancelsRead、FailureTests 的停止与部分写入用例，已验证。检查与发送仍非原子操作 |
| 高。页面在等待或焦点事件中可改变交付目标 | Browser.status、LoginPage、PageScripts。旧版只核对首个表单目标，未复核指定 profile 和提交覆盖 | 核对 contextId，检查表单归属、base URL、formaction、完整页面地址、可见性、类型和已指定的账号标记。新流程强制浏览器返回独立标签页地址 | LoginPageTests、SecondFactorTests.testChangedFormDuringAuthorization、testAccountChangesDuringPageFill、testAccountTabAndOriginAreBound，已验证。网站仍可在收到值后自行处理 |
| 高。把普通密码许可用于第二因素会集中风险 | TaskRecord.Scope、TaskStore、SecondFactor、JobRunner.boundLogin、Settings。新增能力的设计风险 | 手动声明、单条目与指定账号、单人同页流程，180 秒内只尝试一次。仅 Broker 交付。服务身份另行许可。仅实现工作流约束 | SecondFactorTests 的三步、重放、重启、拒绝、取消、畸形响应、时间窗口与服务身份用例，Chrome 本地 HTTPS 验证通过。真实授权待验 |
| 高。隐藏内容可能被写入普通字段，创建响应缺字段仍可能报成功 | ItemDocument.set、setPassword、confirmsCreation，JobRunner.create、edit。可能误存秘密或误报更新 | 限制隐藏字段类型，禁止通过通用编辑器修改 OTP。确认条目编号与分类，核对新建回执的库、标题、隐藏值和指定字段。写后不能确认时返回 74。保留通行密钥保护与先启用后清理 | HardeningTests.testSecretCannotBecomeVisibleTextAndOTPCannotBeEdited、testIncompleteCreationReturnsUnknownWithoutRepeatingWrite、AcceptanceTests.test17/18、FailureTests 的部分失败用例，已验证。真实历史恢复待验 |
| 中。指定个人账户与受限服务绑定冲突 | Settings.identity、PassAgentCLI/Commands.exec。显式账号可能覆盖项目要求或白名单库的预期身份 | 拒绝项目账号冲突、受限库和 OTP 任务的身份切换。服务路径无失败回退，旧兼容组件不能用于 OTP。无白名单的普通原生配置仍保留旧版显式账户选择，写入仍由个人身份执行 | HardeningTests.testNativeServiceBindingCannotBeOverriddenUnderVaultPolicy、ServiceDiscoveryTests、SecondFactorTests.testServiceOTPFailureDoesNotSwitchIdentity，已验证 |
| 中。业务程序继承了上游 1Password 认证变量 | ProgramRunner.run。可信程序及后代可能意外获得额外访问能力 | 移除服务令牌、OP_SESSION 与 OP_CONNECT_ 前缀变量，保留其他宿主环境。对不可信程序应改用独立环境和代办服务 | HardeningTests.testEnvironmentDropsAmbient1PasswordAuthentication，已验证。其他供应商变量仍可能继承 |
| 中。IPC 解码不一定经过命令行参数构造器 | Job.checkNames、TaskStore.load、Broker.handle。重复字段会影响字典构造，任务编号及引用语法需要复查 | 拒绝重复或空字段，按语法重新解析引用，核对记录编号、权限、已停止请求。未知命令和多余参数不原样回显 | HardeningTests.testScopeRejectsDuplicateFieldsAfterDecoding、testNoUnknownOrMalformedFieldOrArgumentEcho、TeamTests，已验证。没有实现系统级对话认证 |
| 中。安装或回退版本字符串未充分限制 | scripts/install.sh。异常本地版本元数据可能导致切换到预期目录外 | 限制版本字符和首字符，拒绝符号链接形式的回退版本目录。继续保留原来的同名保护和 helper 升级策略 | HardeningTests.testRollbackRefusesUnexpectedVersion、AcceptanceTests.test20，临时 HOME 中已验证。没有对抗恶意安装包或同 UID 的目录竞争 |

## 复核通过的既有控制与剩余事项

| 范围 | 已核对 | 残余风险和建议 |
|---|---|---|
| IPC、任务与协作 | System.swift 双向 getpeereid、帧长度、专属终端，TaskStore 私有目录和文件检查，TeamTests 并发、主体与拒绝同步 | 高，若调用方不可信。同 UID 与环境变量不能当认证。下一步采用受控签名服务和独立身份。没有对话标识的普通任务不能保证跨任务拦截 |
| 输出与保存 | StreamMasker 分块、常见编码及双流，Sandbox 自动核对合成隐藏值、用途卡、参数和状态，目录仅保留线索。定位接口单独输出完整编号 | 中。变形输出、URL、标题和使用者填入的元数据仍敏感。非终端输出可以重定向到文件，定位接口不能强制只进入可信管道。禁止保存原始审计结果 |
| 生命周期与取消 | 进程读写超时、断连、同任务取消、停止记录、单次任务退出、写入未知结果。程序启动后由调用方管理 | 中。停止记录持久化失败、系统强制终止和发送后取消不能保证撤回。结束任务后单独管理程序、Cookie 和会话 |
| 服务账户和钥匙串 | OpSignature、ExistingKeychain、KeychainHelper、Settings 的代码路径及模拟服务身份。没有运行真实 helper 的令牌读写、自检或设备授权 | 高，若令牌授权过宽。旧组件、签名替换、CLI 版本、身份绑定、密钥链弹窗需独立验收。服务端仅授权专用低风险库。原生 helper 的参数限制不能替代服务端策略 |
| 依赖及升级 | SwiftPM 无外部包依赖。安装与回退在临时目录验证。实际浏览器使用临时配置、临时证书公钥绑定和临时端口 | 中。OpenCLI、扩展、op 路径和接收程序仍是信任点。发布前补制品签名、独立来源验证和回退兼容测试。新 helper 拒绝旧版 inject，旧 helper 可能拒绝 OTP，禁止自动更换 |
| 安全承诺 | 调整 README、SECURITY 和 Skill 中对无泄露、指纹次数、改密结果和登录提交的描述 | 同用户 Full Access 的强制隔离仍属设计，详见隔离方案。模拟调用数不代表指纹次数 |

## 复测与放行

按 docs/evaluation.md 中当前版本的环境和命令复测。仅使用 Debug 测试入口、FakeOp、FakeCard、独立浏览器配置和本地模型替身。Release 构建做编译、临时目录安装、签名完整性、Skill、版本与帮助检查。真实授权、真实写入和权限变更单独按 docs/device-checklist.md 申请确认。没有通过相应验收前不替换日常安装。
