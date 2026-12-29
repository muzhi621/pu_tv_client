<template>
  <div class="p-3 sm:p-4 space-y-5 sm:space-y-6 max-w-5xl mx-auto">
    <div class="p-3 sm:p-4 bg-ios-card rounded-2xl flex flex-row items-center justify-between border border-ios-border/20 shadow-[0_8px_30px_var(--color-ios-shadow)]">
      <div class="flex items-center gap-2 sm:gap-3">
        <div class="w-2.5 h-2.5 rounded-full" :class="serverOnline ? 'bg-emerald-500 shadow-[0_0_12px_#10b981] animate-pulse' : 'bg-red-500 shadow-[0_0_12px_#ef4444]'"></div>
        <span class="text-xs sm:text-sm font-bold text-ios-text-h">局域网同步服务器</span>
      </div>
      <span class="text-[10px] sm:text-[11px] font-mono font-bold px-2 py-1 rounded-md" :class="serverOnline ? 'text-ios-blue bg-ios-blue/10' : 'text-red-500 bg-red-500/10'">
        {{ serverOnline ? `连接正常，版本号：v ${remoteVersion}` : '连接异常' }}
      </span>
    </div>

    <div v-for="group in groupList" :key="group.label">
      <div class="space-y-2 sm:space-y-3">
        <div class="px-1 text-[10px] sm:text-xs font-bold text-ios-text/80 uppercase tracking-wider text-left">
          {{ group.label }}
        </div>
        <div :class="[group.gridClass, 'gap-3 sm:gap-4']">
          <router-link v-for="item in group.menuList" :key="item.path" :to="item.path" :class="[item.colClass, cardBaseClass]">
            <div class="flex items-center gap-3 sm:gap-4 text-left">
              <div class="w-8 h-8 rounded-xl flex items-center justify-center shrink-0" :class="item.iconBgClass">
                <component :is="item.icon" class="w-4 h-4 stroke-[2.5]" />
              </div>
              <div class="flex flex-col">
                <span class="text-sm sm:text-[15px] font-bold text-ios-text-h">{{ item.title }}</span>
                <span class="text-xs text-ios-text mt-0.5" :class="item.descShowClass">
                  {{ item.desc }}
                </span>
              </div>
            </div>
            <ChevronRightIcon class="w-4 h-4 text-ios-text/30 group-hover:text-ios-text-h transition-colors" />
          </router-link>
        </div>
      </div>
    </div>

    <div class="bg-ios-card border border-ios-border/20 rounded-2xl p-3.5 sm:p-4 space-y-3 text-left">
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs sm:text-sm font-bold text-ios-text-h flex items-center gap-2">
          <ShieldCheckIcon class="w-4 h-4 text-emerald-500" />
          运维诊断（只读快照，不含凭证明文）
        </span>
        <button class="px-3 py-1.5 rounded-lg text-xs font-semibold bg-ios-blue text-white cursor-pointer" @click="loadDiagnostics">刷新</button>
      </div>

      <div v-if="snapshot" class="grid grid-cols-2 sm:grid-cols-3 gap-2 text-[11px] text-ios-text">
        <div>配置版本：<b class="font-mono">{{ snapshot.revision }}</b></div>
        <div>托管配置：<b>{{ snapshot.managed ? '是' : '否' }}</b></div>
        <div>线路 / 站点：<b>{{ snapshot.sourceCount }} / {{ snapshot.siteCount }}</b></div>
        <div>默认站点：<b class="font-mono">{{ snapshot.defaultSiteId || '-' }}</b></div>
        <div>智能排序：<b>{{ snapshot.healthSortEnabled ? '开' : '关' }}</b></div>
      </div>

      <div v-if="panDiagnostic.length" class="space-y-1.5 text-[11px] border-t border-ios-border/20 pt-2">
        <div v-for="item in panDiagnostic" :key="item.id" class="flex flex-wrap items-center gap-x-2 gap-y-0.5">
          <span class="font-bold text-ios-text-h">{{ item.name }}</span>
          <span class="font-mono text-ios-gray">{{ item.file }} · {{ item.keys.join(', ') }}</span>
          <span :class="item.configured ? 'text-emerald-500' : 'text-ios-gray'">
            {{ item.configured ? `已配置 ${item.length} 字` : '未配置' }}
          </span>
          <span v-if="item.note" class="text-ios-gray">{{ item.note }}</span>
        </div>
      </div>

      <div class="flex justify-end border-t border-ios-border/20 pt-2">
        <button class="px-3 py-1.5 rounded-lg text-xs font-semibold bg-zinc-500/10 text-red-500 cursor-pointer" @click="resetStats">
          重置站点成功率统计
        </button>
      </div>
    </div>
  </div>
</template>

<script setup>
import { ref, onMounted } from 'vue'
import { Link as LinkIcon, Search as SearchIcon, Key as KeyIcon, Tv as TvIcon, Globe as GlobeIcon, EyeOff as EyeOffIcon, RefreshCw as RefreshIcon, ChevronRight as ChevronRightIcon, Info as InfoIcon, FileText as FileTextIcon, Heart as HeartIcon, Tag as TagIcon, Cloud as CloudIcon, ShieldCheck as ShieldCheckIcon } from 'lucide-vue-next'
import { api } from '@/services/api.js'
import { useToastStore } from '@/store/toast.js'

const toast = useToastStore()
const serverOnline = ref(false)
const remoteVersion = ref('0.0.0')
const snapshot = ref(null)
const panDiagnostic = ref([])

const loadDiagnostics = async () => {
  const [snap, pan] = await Promise.all([api.getConfigSnapshot(), api.getPanDiagnostic()])
  snapshot.value = snap.isOk ? snap.data : null
  panDiagnostic.value = pan.isOk && Array.isArray(pan.data?.providers) ? pan.data.providers : []
}

const resetStats = async () => {
  if (!window.confirm('清除本机记录的站点成功率统计并恢复配置顺序？')) return
  const res = await api.resetVodStats()
  if (res.isOk) {
    toast.show('已重置站点成功率统计', 'success')
    loadDiagnostics()
  } else {
    toast.show(res.msg || '重置失败', 'error')
  }
}
const cardBaseClass = `
  flex items-center justify-between p-3 sm:p-4 no-underline bg-ios-card
  border border-ios-border/20 rounded-2xl shadow-[0_8px_30px_var(--color-ios-shadow)]
  transition-all hover:scale-[1.01] active:scale-[0.98] group
`
const checkServerStatus = async () => {
  try {
    const res = await api.getVersion()
    if (res.isOk && res.data?.version) {
      serverOnline.value = true
      remoteVersion.value = res.data.version
    } else {
      serverOnline.value = false
    }
  } catch {
    serverOnline.value = false
  }
}

onMounted(() => {
  checkServerStatus()
  loadDiagnostics()
})
const groupList = [
  {
    label: '电视输入控制',
    gridClass: 'grid grid-cols-1 md:grid-cols-2',
    menuList: [
      {
        path: '/movie',
        title: '链接解析',
        desc: '推送视频链接，电视直接打开直播间',
        icon: LinkIcon,
        iconBgClass: 'bg-blue-500/10 text-blue-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      },
      {
        path: '/search',
        title: '搜索页面',
        desc: '大屏联动键盘同步打字',
        icon: SearchIcon,
        iconBgClass: 'bg-indigo-500/10 text-indigo-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      }
    ]
  },
  {
    label: '账户凭证',
    gridClass: 'grid grid-cols-1 md:grid-cols-2',
    menuList: [
      {
        path: '/pan',
        title: '网盘登录配置',
        desc: '夸克 / UC / 百度 / 瓜子，扫码闪退时改用网页写入',
        icon: CloudIcon,
        iconBgClass: 'bg-sky-500/10 text-sky-500',
        colClass: 'md:col-span-2',
        descShowClass: 'hidden sm:block'
      },
      {
        path: '/cookie',
        title: '各平台 Cookie 管理',
        desc: '哔哩哔哩 / 虎牙 / 抖音 / 快手 / YY / SOOP / Twitch',
        icon: KeyIcon,
        iconBgClass: 'bg-purple-500/10 text-purple-500',
        colClass: 'md:col-span-2',
        descShowClass: 'hidden sm:block'
      }
    ]
  },
  {
    label: '电视配置',
    gridClass: 'grid grid-cols-1 md:grid-cols-2',
    menuList: [
      {
        path: '/iptv',
        title: 'IPTV 直播源',
        desc: '推送播放列表地址与请求头',
        icon: TvIcon,
        iconBgClass: 'bg-cyan-500/10 text-cyan-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      },
      {
        path: '/proxy',
        title: '网络代理',
        desc: '接口与播放代理设置',
        icon: GlobeIcon,
        iconBgClass: 'bg-teal-500/10 text-teal-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      },
      {
        path: '/tags',
        title: '标签管理',
        desc: '添加、编辑与删除标签',
        icon: TagIcon,
        iconBgClass: 'bg-amber-500/10 text-amber-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      },
      {
        path: '/danmaku',
        title: '弹幕关键词过滤',
        desc: '自定义黑名单屏蔽词',
        icon: EyeOffIcon,
        iconBgClass: 'bg-zinc-500/10 text-zinc-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      },
      {
        path: '/sync',
        title: '数据导入与导出',
        desc: '备份与迁移',
        icon: RefreshIcon,
        iconBgClass: 'bg-rose-500/10 text-rose-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      }
    ]
  },
  {
    label: '系统信息与维护',
    gridClass: 'grid grid-cols-1 md:grid-cols-2',
    menuList: [
      {
        path: '/log',
        title: '系统日志查看与下载',
        desc: '分析日志输出',
        icon: FileTextIcon,
        iconBgClass: 'bg-amber-500/10 text-amber-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      },
      {
        path: '/about',
        title: '关于程序',
        desc: '运行版本与环境说明',
        icon: InfoIcon,
        iconBgClass: 'bg-slate-500/10 text-slate-500',
        colClass: '',
        descShowClass: 'hidden sm:block'
      }
    ]
  },
  {
    label: '支持开发者',
    gridClass: 'grid grid-cols-1 md:grid-cols-2',
    menuList: [
      {
        path: '/donate',
        title: '捐赠支持',
        desc: '项目好用可以赞助开发者',
        icon: HeartIcon,
        iconBgClass: 'bg-pink-500/10 text-pink-500',
        colClass: 'md:col-span-2',
        descShowClass: 'hidden sm:block'
      }
    ]
  }
]
</script>
