import Foundation

/// No raw titles, usernames, full URLs or item fields. Only coarse site hints and fixed labels.
enum DirectoryAudit {
    private struct Entry: Decodable {
        struct Link: Decodable { let href: String? }
        let id, title, category: String
        let urls: [Link]?
    }

    private static let labels = """
    1Password|1password,bitwarden,lastpass,密码管理
    社保医保|社保,医保,公积金,人社,12333,医疗保障,养老保险,社会保险
    政务身份|政务,公安,身份证,护照,交管,12123,居住证,签证,出入境,随申办,浙里办,粤省事,个税,电子税务,税务,税局,gov.cn,gov.hk,gov.uk,irs.gov,学信网,户籍
    医疗|医院,健康,体检,病历,挂号,诊所,平安好医生
    银行与信用卡|银行,信用卡,储蓄卡,银行卡,借记卡,bank,visa card,mastercard,american express,amex,icbc,cmbchina,ccb.com,hsbc,boc.cn,unionpay,银联,网银,招行,工行,建行,农行,浦发,民生卡,中行,汇丰,中银,渣打,众安,za bank,wise.com,airwallex,payoneer,revolut
    支付宝|支付宝,alipay,蚂蚁金服
    微信支付|微信支付,财付通,wechat pay,tenpay,微信商户
    收款结算|paypal,stripe,收款,结算,提现,聚合支付,付款,支付,钱包,转账,余额宝,商户号,payments
    投资和借贷|证券,股票,基金,理财,融资,贷款,信贷,借贷,保险公司,期货,券商,富途,老虎证券,盈透,ibkr,schwab,moomoo,长桥,同花顺,东方财富,征信
    数字资产|binance,币安,okx,欧易,coinbase,bybit,crypto,bitcoin,助记词,metamask,区块链,数字货币,冷钱包,比特币
    恢复凭据|recovery,backup code,2fa,totp,救援,应急包,备份码,备用码,恢复码,恢复密钥,验证码,两步验证
    手机运营商|手机号,运营商,携号,esim,sim卡,10086,10010,189.cn,中国移动,中国联通,中国电信,中国广电,电信营业厅,联通营业厅,移动营业厅,cmhk,数码通,电讯盈科
    Apple|apple.com,apple id,appleid,icloud,苹果账户,苹果账号,苹果id
    Google|google.com,gmail,谷歌账号,谷歌账户,谷歌邮箱
    Microsoft|microsoft,hotmail,outlook,live.com,office.com,微软,onedrive
    邮箱|email,邮箱,qqmail,mail.,.mail,163.com,126.com,proton.me,fastmail,zoho,雅虎邮箱
    微信|微信,wechat,weixin
    QQ|qq.com,腾讯qq
    小米账号|小米账号,小米账户,account.xiaomi,mi.com
    华为账号|华为账号,华为帐号,id.huawei
    安防与位置|门锁,门禁,摄像头,监控,行车记录,定位,智能家居,智能家庭,米家,海康,萤石,摄像机,家用路由,home assistant,智能车,特斯拉,tesla,蔚来,理想汽车,小鹏,车联网
    组织管理|超级管理员,超级管理,总管理员,组织管理,管理员,admin,root,owner,超管,主账号,主帐号,管理后台,后台管理,控制台,密钥管理,单点登录,sso,okta
    财务与人事|工资,财务,薪资,薪酬,报销,发票,人事,人力资源,员工档案,发薪,对公,用友,金蝶,法人,公章,合同签,电子签
    客户与业务|客户,crm,erp,订单后台,订单系统,用户数据,用户中心,学员,会员管理,教务,招生,商家后台,商家版,商户平台,开放平台,店铺,店长,卖家,运营后台
    域名和证书|域名,dns,cloudflare,godaddy,namecheap,namesilo,万网,备案,ssl,certbot,letsencrypt,证书,registrar
    云基础设施|腾讯云,阿里云,华为云,七牛,青云,火山引擎,百度云,又拍云,cloudbase,aliyun,alibabacloud,amazonaws,aws.,aws ,tencentcloud,cloud.tencent,huaweicloud,azure.,digitalocean,vercel,netlify,linode,vultr,heroku,railway.app,supabase,firebase,linode,oracle cloud,宝塔,服务器,云主机,vps,生产环境,production,数据库,mysql,postgres,redis,kubernetes,运维,堡垒机,容器,oss桶,对象存储
    GitHub|github,gitlab,gitee,代码仓库,bitbucket,docker.com,docker hub,npmjs
    远程与网络|vpn,ssh,远程,remote,路由器,交换机,防火墙,宽带,zerotier,tailscale,anydesk,teamviewer,sunlogin,向日葵,todesk,frp.,openwrt,群晖,synology,威联通,nas ,nas.,网关,代理,内网穿透,机场
    数据与协作|飞书,lark.,feishu,钉钉,dingtalk,企业微信,slack,notion,confluence,dropbox,百度网盘,阿里云盘,网盘,云盘,网存,坚果云,石墨文档,腾讯文档,语雀,网校,zoom.,腾讯会议
    开发密钥|令牌,秘钥,密钥,私钥,secret,access key,生产key,token,api key,apikey,api-key,api_key,appkey,app key,api.,接口密钥,webhook
    电商与消费|淘宝,天猫,京东,拼多多,美团,饿了么,咸鱼,闲鱼,小红书商城,amazon.,taobao,tmall,jd.com,meituan,pinduoduo,1688,ebay,aliexpress,携程,ctrip,滴滴,trip.com,airbnb,booking.com,航空
    内容与社交|抖音,小红书,快手,视频号,公众号,微博,知乎,哔哩哔哩,bilibili,youtube,twitter,x.com,instagram,facebook,telegram,tiktok,linkedin,discord,豆瓣,百家号,推特
    AI 工具|chatgpt,openai,claude,anthropic,gemini,deepseek,通义,midjourney,智谱,perplexity,cursor.com,豆包,coze,ollama,硅基流动,kiro,poe.com
    普通工具|canva,figma,剪映,adobe,sketch,grammarly,翻译,deepl,幕布,印象笔记,typora,字体,unsplash,iconfont
    影音与阅读|netflix,spotify,爱奇艺,优酷,腾讯视频,音乐,芒果tv,喜马拉雅,阅读,读书,kindle,disneyplus,优酷,电影
    身份与支付|税务,深圳税务,电子口岸,12345,政务,公安局,居住登记,海关,户政,市民卡,社保卡,社保局,随申,个税,电子签章,居住证,税局,人力资源和社会保障,移民局,出入境,12367,签注,人脸识别,平安壹账通,卡号,存折,swift code,网商银行,银证,信托,征信,借款,财付,金融,银商,法大大,数字证书
    统一认证|账号中心,通行证,身份认证,统一身份,统一认证,统一登录,账户中心,用户认证,身份验证,onenote,login.microsoft,accounts.google,idp.,account.,accounts.,auth0,身份中心,passport.,keycloak
    消息与通讯|网易邮箱,阿里邮箱,foxmail,qq邮箱,googlemail,fastmail,whatsapp,signal.org,line.me,skype,钉钉,网易账号,网易帐号,邮箱大师,邮箱服务,雅虎,短信,接码,通讯录,飞信
    工商和税务|政采,工商,信用中国,电子营业执照,营业执照,增值税,工商局,企查查,税盘,企信,登记注册,印章,政府采购,税务,企业信用
    公司资产|管理系统,运营系统,业务系统,后台,机房,运维,终端管理,云管理,权限管理,账号管理,控制面板,商户,供应商,企业版,员工,多维表格,企业管理,公有云,企业服务,内部系统,经销商,分销商,商家,客服系统,办公系统,oa系统,平台管理,合作商,商店管理,经办人,审计,工作台,管理端
    存储或远程|vpn,服务器,云储存,云存储,网络硬盘,网络存储,迅雷云盘,阿里盘,对象储存,路由,软路由,虚拟机,云电脑,远程桌面,跳板机,代理商,私有云,家庭云,共享盘,ftp.,vpn.,sftp,磁盘,硬盘,备份,tunnel,面板,网关,openwrt
    家庭与出行|门铃,智能家居,物业,小区,密码锁,解锁,燃气,电网,水电,供电,房产,房屋,租房,住房,车辆,停车,车主,车管,小区门,车钥匙,家庭安全
    应用发布|appstoreconnect,itunesconnect,play.google,developer.,应用市场,开发者,开放平台,应用商店,应用分发,小程序,uniapp,uni-app,蒲公英,证书,签名
    会员与消费|会员,商城,商场,超市,商店,下单,海淘,团购,购物,外卖,打车,租车,酒店,旅行,旅游,机票,航空,铁路,高铁,购票,拼团,快递,顺丰,物流
    教育与学习|教育,学堂,大学,考试,考研,培训,慕课,网校,课堂,老师,学生,学校,教务,家长,教育局,课程
    设计和效率|设计,图片,素材,翻译,词典,笔记,工具箱,图标,思维导图,文库,编辑器,壁纸,画图,字体
    游戏和社区|论坛,游戏,steam,社区,视频,影音,动漫,小说,音乐,读书,影城,影视,播客,漫画,博客,小游戏
    测试环境|开发测试,测试环境,沙盒,sandbox,预发布,staging,测试账号,演示账号,测试帐号,仅测试
    """.split(separator: "\n").map { row -> (String,[String]) in
        let pair = row.split(separator: "|")
        return (String(pair[0]),pair[1].split(separator:",").map(String.init))
    }

    private static let hostLabels = [
        "mail.qq.com":"腾讯邮箱","exmail.qq.com":"腾讯企业邮箱","mp.weixin.qq.com":"微信公众号",
        "pay.weixin.qq.com":"微信支付","work.weixin.qq.com":"企业微信","cloud.tencent.com":"腾讯云",
        "console.cloud.tencent.com":"腾讯云控制台","accounts.google.com":"Google 登录",
        "aws.amazon.com":"亚马逊云","console.aws.amazon.com":"亚马逊云控制台",
        "drive.google.com":"Google 云盘","mail.google.com":"Gmail","developer.apple.com":"Apple 开发者",
        "12306.cn":"铁路客运","12123.gov.cn":"交管服务","10086.cn":"中国移动","10010.com":"中国联通",
        "1688.com":"阿里巴巴批发","163.com":"网易","126.com":"网易邮箱"
    ]
    private static let products = ["群晖":"群晖","synology":"群晖","diskstation":"群晖","openwrt":"OpenWrt",
        "路由器":"路由器","router":"路由器","tp-link":"TP-Link","tplink":"TP-Link","华硕":"华硕","asus":"华硕",
        "unifi":"UniFi","ubiquiti":"UniFi","nvr":"录像管理","海康":"海康","home assistant":"Home Assistant",
        "宝塔":"宝塔面板","docker":"Docker","portainer":"Portainer","jenkins":"Jenkins","gitlab":"GitLab",
        "grafana":"Grafana","proxmox":"Proxmox","esxi":"ESXi","nextcloud":"Nextcloud","wordpress":"WordPress",
        "mysql":"MySQL","redis":"Redis","mikrotik":"MikroTik","nas":"网络存储","tailscale":"Tailscale",
        "openai":"OpenAI","github":"GitHub","cloudflare":"Cloudflare","飞书":"飞书","微信":"微信",
        "12306":"铁路客运","铁路":"铁路客运","支付宝":"支付宝","无线":"无线网络","wifi":"无线网络"]
    // No network probes. Match only known protocol, port and path cues in saved URLs.
    static func localCues(_ urls: [String], title: String) -> [String] {
        var clues = Set<String>()
        let ports = [22:"SSH",3389:"远程桌面",5900:"屏幕共享",5000:"存储或自建应用",5001:"存储或自建应用",
                     8006:"虚拟机控制台",8123:"智能家居",32400:"媒体库",8096:"媒体库",8920:"媒体库",9091:"下载服务",
                     9443:"管理面板",9000:"管理面板",8888:"管理或开发面板",8443:"管理面板",8080:"自建网页服务",
                     3000:"开发或自建服务",3001:"开发或自建服务",5173:"本机开发",3306:"数据库",5432:"数据库"]
        let schemes = ["ssh":"SSH","rdp":"远程桌面","vnc":"屏幕共享","smb":"文件共享","ftp":"文件传输","sftp":"文件传输"]
        let paths = ["wp-admin":"WordPress","wp-login.php":"WordPress","cgi-bin/luci":"OpenWrt","webman":"群晖管理",
                     "phpmyadmin":"数据库管理","jupyter":"开发环境","grafana":"监控看板","nextcloud":"文件共享",
                     "portainer":"容器管理","webdav":"文件共享","qbittorrent":"下载服务","transmission":"下载服务",
                     "router":"路由器","admin":"管理入口","dashboard":"控制面板"]
        for url in urls {
            guard let p=URLComponents(string:url.contains("://") ? url : "https://"+url), let h=p.host?.lowercased() else {continue}
            if let s=p.scheme, let hint=schemes[s.lowercased()] {clues.insert(hint)}
            if let n=p.port, let hint=ports[n] {clues.insert(hint)}
            if h=="localhost" || h=="127.0.0.1" || h=="[::1]" { clues.insert("本机服务") }
            if h.hasSuffix(".local") || h.hasSuffix(".lan") || h.range(of:#"^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)"#,options:.regularExpression) != nil {clues.insert("局域网")}
            for (key,value) in paths where p.path.lowercased().contains("/"+key) {clues.insert(value)}
        }
        for label in ["ssh","vnc","rdp","vpn","ftp","smb","nas","群晖","本机","测试","开发","服务器","路由器","面板","下载","云盘","管理","办公","课程","教务","财务","支付","社保","身份证","车票","火车票","域名","云端","钉钉","飞书","github","docker","密码锁","门禁","后台"] where title.contains(label) {
            clues.insert(label.allSatisfy({ $0.isASCII }) ? label.uppercased():label)
        }
        return clues.sorted().map {"用途·"+$0}
    }

    static func summarize(_ data: Data, vault: String) throws -> [[String:String]] {
        if data.isEmpty || String(decoding: data.prefix(12), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "null" { return [] }
        guard let entries = try? JSONDecoder().decode([Entry].self, from:data) else {
            throw Failure(.unavailable,"无法识别目录，未读取条目详情。",cause:.failed)
        }
        return entries.map { item in
            let hosts = (item.urls ?? []).compactMap { $0.href }.compactMap { url -> String? in
                let input = url.contains("://") ? url : "https://" + url
                return URLComponents(string: input)?.host?.lowercased()
            }
            let title = item.title.lowercased().replacingOccurrences(of: #"[^\s@]+@[a-z0-9_.-]+"#,with:" ",options:.regularExpression)
            let siteName = hosts.compactMap(AuditSuffixes.displaySite).first ?? ""
            let text = ([title] + hosts).joined(separator:" ")
            var hints = labels.compactMap { label, keys in
                keys.contains(where: { key in key == "x.com" ? siteName == key : text.contains(key) }) ? label : nil
            }
            if hosts.contains(where: { h in h == "localhost" || h.contains(":") || h.range(of: #"^\d{1,3}(\.\d{1,3}){3}$"#, options:.regularExpression) != nil }) { hints.append("设备或主机地址") }
            if !hosts.isEmpty && siteName.isEmpty { hints.append("非标准站点") }
            for (domain, label) in hostLabels.sorted(by: { $0.key < $1.key }) where hosts.contains(where: { $0 == domain || $0.hasSuffix("." + domain) }) {
                hints.append("产品·"+label)
            }
            if siteName.isEmpty {
                hints += localCues((item.urls ?? []).compactMap { $0.href }, title:title)
                for (key,label) in products.sorted(by: { $0.key < $1.key }) where title.contains(key) { hints.append("线索·"+label) }
            }
            let types = ["LOGIN","PASSWORD","SECURE_NOTE","API_CREDENTIAL","SSH_KEY","SERVER","DATABASE","CREDIT_CARD","BANK_ACCOUNT","IDENTITY","PASSPORT","MEDICAL_RECORD","SOCIAL_SECURITY_NUMBER","DRIVER_LICENSE","OUTDOOR_LICENSE","MEMBERSHIP","EMAIL_ACCOUNT","WIRELESS_ROUTER","SOFTWARE_LICENSE","DOCUMENT","CUSTOM"]
            let suffix = TextRules.isID(item.id) ? String(item.id.suffix(7)) : String(Conversation.digest(item.id).prefix(7))
            let org = ["公司","企业","工作账号","工作帐号","团队","对公","组织","公司用","corporate","business"].contains(where:title.contains)
            let personal = ["个人","私人","家用","自用","家庭","personal"].contains(where:title.contains)
            return ["ref":suffix, "vault":vault, "type":types.contains(item.category) ? item.category : "OTHER",
                    "site":siteName, "owner": org == personal ? "?" : (org ? "work":"self"), "signals":hints.joined(separator:"|")]
        }
    }
}
