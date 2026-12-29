# Gateway V041 计量复核

部署前备份 PostgreSQL、程序和管理端，在恢复库执行两次 up 和一次 verify。Finance 保持 V013，全部模块合计 73 项。对比旧表逐行摘要、序列、预留和流水，排空在途请求后再切换。迁移只建证据表、裁决表和报告视图，不自动裁决旧单。回退时保留新增表和裁决，禁止用旧备份覆盖切换后产生的账务。

## 交付与计量

- 支持用量选项的 Chat 流由网关请求 usage。客户端显式关闭时只过滤下行 usage。断连后最多尝试再解析同一请求 1.5 秒、256 KiB，不另发付费请求。不能保证上游仍会送达尾帧。
- 下行字节表示网关写入成功，不能证明终端已展示。同步图片先检查数量与价格，再写回。已知成本但未交付时释放预留，记录平台成本。异步任务按结果可用性判定，未观测字节为空。
- 无法计价时进入人工复核。自创建满 60 分钟后，worker 仅对无计量、无金额且预留一致的符合条件记录释放。账务冲突继续告警。终态不可补扣。
- 证据仅保留协议、受限格式的请求标识、用量来源、终帧、上下行字节和异常阶段等。新结算在写用量日志的事务内关联日志 ID。旧单不能仅凭时间自动关联。

## 结算管理

查询权限 gateway:settlement:query。GET /admin/gateway/settlement/metering 支持 filter=pending、unknown、history、all，orderId 为数字订单号，before 为排他游标，每页 50 条。汇总按全部终态计算，不随分页变化。最近 24 小时同用户、Key 或渠道至少 3 次异常展示前 50 组，供人工排查，不自动封禁。

成本以微美元计。METERED 为按快照计量成本，非上游账单证明。NOT_INCURRED 表示未调用或明确拒绝。已知毛利只计上述两类和 RECONCILED。UNKNOWN 缺证据，收入单列。ESTIMATED 为估算，独立展示。旧版已释放且缺证据的订单也可能显示 UNKNOWN，不能据此推断发生损失。概览保持原账口径。

追加裁决需 gateway:settlement:resolve。POST /admin/gateway/settlement/metering/decision 提交 sid、decision、reason。ACK_UNKNOWN、ACK_LOSS 不填金额且不改变成本。ESTIMATED、RECONCILED 填非负整数总成本 amount，需在依据中说明来源，不填密钥或请求正文。允许估算后再核对，核对后锁定。操作员由登录身份确定。裁决不修改订单、余额、Key、原始用量或 Finance 流水。系统历史裁决另经受控事务白名单执行，操作员为 0。
