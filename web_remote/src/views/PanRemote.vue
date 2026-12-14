<template>
  <div class="p-3 sm:p-4 lg:p-6 text-left max-w-3xl mx-auto space-y-4 sm:space-y-5">
    <div class="px-1">
      <div class="text-[10px] sm:text-xs font-bold text-ios-text/80 uppercase tracking-wider">网盘登录配置</div>
      <p class="mt-2 text-xs sm:text-[13px] leading-relaxed text-ios-text">
        在这里粘贴 Cookie，会立即写入电视上 TVBox 加固 jar 的登录态。电视端不必再扫码——配置中心的扫码在部分盒子上会直接退出程序。
      </p>
      <p class="mt-1 text-[11px] leading-relaxed text-ios-gray">
        获取方式：在电脑浏览器登录对应网盘，从开发者工具或抓包工具复制完整 Cookie（不是 URL，也不是二维码内容）。保存后回到电视重新进入影音即可生效。
      </p>
    </div>

    <div
      v-for="item in providers"
      :key="item.id"
      class="bg-ios-card dark:bg-ios-card border border-ios-border/20 dark:border-ios-border/30 rounded-2xl shadow-[0_8px_30px_var(--color-ios-shadow)] overflow-hidden"
    >
      <button
        class="w-full flex items-center justify-between p-3.5 sm:p-4 cursor-pointer hover:bg-ios-bg/60 dark:hover:bg-ios-border/10 transition-colors"
        @click="toggle(item.id)"
      >
        <span class="flex items-center gap-2.5">
          <span class="text-sm sm:text-[15px] font-bold text-ios-text-h dark:text-ios-text-h">{{ item.name }}</span>
          <span
            class="text-[10px] sm:text-[11px] font-bold px-2 py-0.5 rounded-md"
            :class="item.configured ? 'text-emerald-500 bg-emerald-500/10' : 'text-ios-gray bg-ios-border/20'"
          >
            {{ item.configured ? `已配置 ${item.length} 字` : '未配置' }}
          </span>
        </span>
        <ChevronDownIcon
          class="w-4 h-4 text-ios-text/40 transition-transform"
          :class="expanded === item.id ? 'rotate-180' : ''"
        />
      </button>

      <div v-if="expanded === item.id" class="px-3.5 sm:px-4 pb-4 space-y-3">
        <textarea
          v-model="drafts[item.id]"
          :placeholder="`粘贴 ${item.name} 的完整 Cookie...`"
          class="w-full h-28 sm:h-32 p-3 bg-ios-bg dark:bg-ios-bg border border-ios-border/10 dark:border-ios-border/20 rounded-xl text-[13px] sm:text-sm font-medium text-ios-text-h dark:text-ios-text-h outline-none resize-none transition-all focus:border-ios-blue focus:shadow-[0_0_0_3px_rgba(59,130,246,0.12)] placeholder:text-ios-text/40 shadow-inner"
        ></textarea>
        <div class="flex items-center justify-between text-[10px] sm:text-[11px] text-ios-gray font-medium px-0.5">
          <span>已输入 {{ (drafts[item.id] || '').trim().length }} 字</span>
          <span>写入后立即生效，无需重启电视</span>
        </div>
        <div class="flex gap-3">
          <button
            :disabled="loading || !(drafts[item.id] || '').trim()"
            class="flex-1 py-2.5 sm:py-3 bg-ios-blue text-white font-bold rounded-xl text-[13px] sm:text-sm transition-all active:scale-[0.98] disabled:opacity-40 disabled:cursor-not-allowed cursor-pointer"
            @click="save(item)"
          >
            {{ loading ? '正在写入...' : '保存到电视' }}
          </button>
          <button
            :disabled="loading || !item.configured"
            class="flex-1 py-2.5 sm:py-3 bg-zinc-500/10 text-red-500 font-bold rounded-xl text-[13px] sm:text-sm transition-all active:scale-[0.98] disabled:opacity-40 disabled:cursor-not-allowed cursor-pointer"
            @click="clear(item)"
          >
            清除
          </button>
        </div>
      </div>
    </div>
  </div>
</template>

<script setup>
import { ref, reactive, onMounted } from 'vue'
import { ChevronDown as ChevronDownIcon } from 'lucide-vue-next'
import { api } from '@/services/api.js'
import { useToastStore } from '@/store/toast.js'

const toast = useToastStore()
const providers = ref([])
const drafts = reactive({})
const expanded = ref('')
const loading = ref(false)

onMounted(async () => {
  const res = await api.getPanCredentials()
  if (!res.isOk) {
    toast.show(res.msg || '读取电视端配置失败', 'error')
    return
  }
  providers.value = Array.isArray(res.data?.providers) ? res.data.providers : []
  for (const item of providers.value) drafts[item.id] = ''
})

function toggle(id) {
  expanded.value = expanded.value === id ? '' : id
}

async function save(item) {
  const value = (drafts[item.id] || '').trim()
  if (!value) return
  loading.value = true
  const res = await api.savePanCredential(item.id, value)
  loading.value = false
  if (!res.isOk) {
    toast.show(res.msg || '写入电视失败', 'error')
    return
  }
  item.configured = true
  item.length = value.length
  drafts[item.id] = ''
  toast.show(`${item.name} 已写入电视`, 'success')
}

async function clear(item) {
  if (!window.confirm(`清除电视上的 ${item.name} 登录态？`)) return
  loading.value = true
  const res = await api.clearPanCredential(item.id)
  loading.value = false
  if (!res.isOk) {
    toast.show(res.msg || '清除失败', 'error')
    return
  }
  item.configured = false
  item.length = 0
  drafts[item.id] = ''
  toast.show('已清除', 'success')
}
</script>
