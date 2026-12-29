<template>
  <div class="p-3 sm:p-4 lg:p-6 text-left max-w-3xl mx-auto space-y-4">
    <div class="mb-3 px-1 flex items-center justify-between">
      <div class="flex items-center space-x-2 text-[10px] sm:text-xs font-bold text-ios-text/80 uppercase tracking-wider">
        <TerminalIcon class="w-3.5 h-3.5 text-ios-blue animate-pulse" />
        <span>系统实时日志</span>
      </div>
      <div class="text-[10px] sm:text-xs text-ios-gray dark:text-gray-400 font-mono">共 {{ logList.length }} 条记录</div>
    </div>

    <div class="flex gap-1.5 flex-wrap">
      <button
        v-for="cat in categories"
        :key="cat"
        class="px-3 py-1.5 rounded-lg text-xs font-semibold cursor-pointer transition-colors"
        :class="activeCategory === cat ? 'bg-ios-blue text-white' : 'bg-neutral-200 dark:bg-neutral-800 text-ios-text hover:bg-neutral-300 dark:hover:bg-neutral-700'"
        @click="activeCategory = cat"
      >
        {{ categoryLabels[cat] }}
      </button>
    </div>

    <div class="flex gap-2 flex-wrap items-center">
      <input
        v-model="keyword"
        type="text"
        placeholder="关键词过滤..."
        class="flex-1 min-w-[160px] px-3 py-2 rounded-xl text-sm bg-white dark:bg-neutral-800 border border-neutral-200 dark:border-neutral-700 text-ios-text outline-none focus:border-ios-blue"
      />
      <button class="px-3 py-2 bg-ios-blue text-white font-bold rounded-xl text-sm cursor-pointer flex items-center space-x-1.5" @click="refreshLog">
        <RefreshCwIcon class="w-4 h-4" />
        <span>刷新</span>
      </button>
      <button class="px-3 py-2 bg-emerald-500 text-white font-bold rounded-xl text-sm cursor-pointer flex items-center space-x-1.5" @click="downloadLogFile">
        <DownloadIcon class="w-4 h-4" />
        <span>下载</span>
      </button>
      <button class="px-3 py-2 bg-amber-500 text-white font-bold rounded-xl text-sm cursor-pointer flex items-center space-x-1.5" @click="downloadDiagnosticBundle">
        <FileTextIcon class="w-4 h-4" />
        <span>诊断包</span>
      </button>
      <button class="px-3 py-2 bg-red-500 text-white font-bold rounded-xl text-sm cursor-pointer flex items-center space-x-1.5" @click="clearAllLog">
        <Trash2Icon class="w-4 h-4" />
        <span>清空</span>
      </button>
    </div>

    <div class="text-[11px] text-ios-gray dark:text-gray-400 px-1">
      网络回传与诊断包已自动脱敏敏感字段；诊断包含 ABI、启动追踪、Rust 库加载状态及配置版本，便于定位黑屏与安装问题。
    </div>

    <div ref="logContainerRef" class="bg-black border border-neutral-800 rounded-2xl shadow-2xl p-4 font-mono text-[11px] sm:text-xs leading-relaxed max-h-[60vh] overflow-y-auto scroll-smooth">
      <div v-if="logList.length === 0" class="py-16 text-center text-neutral-500 flex flex-col items-center justify-center space-y-2">
        <Loader2Icon class="w-5 h-5 animate-spin text-neutral-600" />
        <span>暂无匹配日志，等待自动拉取...</span>
      </div>
      <div v-else class="space-y-0.5 selection:bg-neutral-700 selection:text-white">
        <div v-for="item in logList" :key="item.seq" class="flex items-start py-0.5 px-1 hover:bg-neutral-900 rounded transition-colors group">
          <span class="w-10 select-none text-neutral-600 text-right pr-2 font-mono text-[10px] sm:text-xs">
            {{ item.seq }}
          </span>
          <span class="w-14 select-none text-ios-blue/80 text-[10px] uppercase pr-1 flex-shrink-0">{{ item.category }}</span>
          <ChevronRightIcon class="w-3.5 h-3.5 text-neutral-600 mt-0.5 pr-0.5 flex-shrink-0 group-hover:text-ios-blue transition-colors" />
          <span class="text-neutral-300 break-all whitespace-pre-wrap flex-1">
            <span class="text-neutral-500 pr-1">{{ item.time }}</span>{{ item.content }}
          </span>
        </div>
      </div>
    </div>
  </div>
</template>

<script setup>
import { ref, watch, onMounted, onUnmounted, nextTick } from 'vue'
import { Terminal as TerminalIcon, RefreshCw as RefreshCwIcon, Download as DownloadIcon, Trash2 as Trash2Icon, ChevronRight as ChevronRightIcon, Loader2 as Loader2Icon, FileText as FileTextIcon } from 'lucide-vue-next'
import { api } from '@/services/api.js'
import { useToastStore } from '@/store/toast.js'

const toast = useToastStore()
const categories = ['all', 'lan', 'info', 'debug', 'warning', 'error']
const categoryLabels = {
  all: '全部',
  lan: '局域网',
  info: '信息',
  debug: '调试',
  warning: '警告',
  error: '错误'
}
const logList = ref([])
const activeCategory = ref('all')
const keyword = ref('')
const cursor = ref(0)
const logContainerRef = ref(null)
let timer = null
let keywordTimer = null

const scrollToBottom = async () => {
  await nextTick()
  if (logContainerRef.value) {
    logContainerRef.value.scrollTop = logContainerRef.value.scrollHeight
  }
}

const fetchLogs = async ({ reset = false, manual = false } = {}) => {
  const res = await api.fetchLogs({
    since: reset ? 0 : cursor.value,
    category: activeCategory.value,
    keyword: keyword.value.trim()
  })
  const payload = res.data ?? {}
  // Older TV builds return a plain string array; keep them readable.
  const entries = Array.isArray(payload)
    ? payload.map((content, index) => ({ seq: index + 1, time: '', category: 'general', content }))
    : (payload.entries || [])
  const isAtBottom = logContainerRef.value
    ? logContainerRef.value.scrollHeight - logContainerRef.value.scrollTop <= logContainerRef.value.clientHeight + 60
    : true

  if (reset) {
    logList.value = entries
  } else if (entries.length) {
    logList.value = [...logList.value, ...entries].slice(-2000)
  }
  cursor.value = Array.isArray(payload) ? logList.value.length : (payload.cursor ?? cursor.value)

  if (entries.length && (manual || isAtBottom)) {
    scrollToBottom()
  }
}

const refreshLog = async () => {
  await fetchLogs({ reset: true, manual: true })
}

const downloadLogFile = async () => {
  const res = await api.downloadLogs()
  if (!res.isOk) {
    toast.show(res.msg || '下载失败', 'error')
  }
}

const downloadDiagnosticBundle = async () => {
  const res = await api.downloadDiagnostic()
  if (!res.isOk) {
    toast.show(res.msg || '诊断包生成失败', 'error')
    return
  }
  toast.show('诊断包已下载', 'success')
}

const clearAllLog = async () => {
  const res = await api.clearLog()
  if (res.isOk) {
    logList.value = []
    cursor.value = 0
    toast.show('清空成功', 'success')
  } else {
    toast.show(res.msg || '清空失败', 'error')
  }
}

watch(activeCategory, () => fetchLogs({ reset: true, manual: true }))
watch(keyword, () => {
  if (keywordTimer) clearTimeout(keywordTimer)
  keywordTimer = setTimeout(() => fetchLogs({ reset: true, manual: true }), 300)
})

const tick = () => {
  if (document.visibilityState === 'visible') {
    fetchLogs({ reset: false })
  }
}

onMounted(async () => {
  await fetchLogs({ reset: true, manual: true })
  timer = setInterval(tick, 2000)
})

onUnmounted(() => {
  if (timer) clearInterval(timer)
  if (keywordTimer) clearTimeout(keywordTimer)
})
</script>
