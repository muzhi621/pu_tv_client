import axios from 'axios'
import { useToastStore } from '@/store/toast.js'

const BASE_URL = ''
const TIMEOUT = 8000
const TEXT_CONTENT_TYPE = 'text/plain; charset=utf-8'
const JSON_CONTENT_TYPE = 'application/json; charset=utf-8'
const FILE_RESPONSE_TYPE = 'blob'

const PAIRING_STORAGE_KEY = 'sutv_lan_pairing'

// The TV's QR carries the 6-digit pairing code in the SPA hash query. Keep it
// in sessionStorage (not localStorage) so closing the tab ends the session.
export function getPairingCode () {
  const hashQuery = window.location.hash.split('?')[1] || ''
  const fromHash = hashQuery.split('&').find(entry => entry.startsWith('pair='))?.slice(5) || ''
  if (/^\d{6}$/.test(fromHash)) {
    sessionStorage.setItem(PAIRING_STORAGE_KEY, fromHash)
    return fromHash
  }
  return sessionStorage.getItem(PAIRING_STORAGE_KEY) || ''
}

export function setPairingCode (code) {
  if (code && /^\d{6}$/.test(code)) {
    sessionStorage.setItem(PAIRING_STORAGE_KEY, code)
  } else {
    sessionStorage.removeItem(PAIRING_STORAGE_KEY)
  }
}

const request = axios.create({
  baseURL: BASE_URL,
  timeout: TIMEOUT
})

request.interceptors.request.use(config => {
  const code = getPairingCode()
  if (code) {
    config.headers['x-purelive-pairing'] = code
  }
  return config
})

const handleErrorTip = msg => {
  const toast = useToastStore()
  toast.show(msg, 'error')
}

function getPureLiveFileName(prefix) {
  const now = new Date()
  const yyyy = now.getFullYear()
  const mm = String(now.getMonth() + 1).padStart(2, '0')
  const dd = String(now.getDate()).padStart(2, '0')
  const HH = String(now.getHours()).padStart(2, '0')
  const nn = String(now.getMinutes()).padStart(2, '0')
  const ss = String(now.getSeconds()).padStart(2, '0')
  return `${prefix}_${yyyy}-${mm}-${dd}T${HH}_${nn}_${ss}.txt`
}

request.interceptors.response.use(
  response => {
    const raw = response.data
    if (response.config.responseType === 'blob') {
      if (response.status < 200 || response.status >= 300) {
        return {
          isOk: false,
          code: response.status,
          msg: `接口请求失败，HTTP ${response.status}`,
          data: null
        }
      }
      const contentType = response.headers['content-type'] || ''
      if (contentType.includes('text/html')) {
        return {
          isOk: false,
          code: response.status,
          msg: '接口不存在，服务返回页面',
          data: null
        }
      }
      const fileName = response.config.downloadTag ? getPureLiveFileName(response.config.downloadTag) : getPureLiveFileName('purelive')
      const link = document.createElement('a')
      link.href = URL.createObjectURL(raw)
      link.download = fileName
      document.body.appendChild(link)
      link.click()
      document.body.removeChild(link)
      URL.revokeObjectURL(link.href)
      return {
        isOk: true,
        code: response.status,
        msg: '下载完成',
        data: raw
      }
    }
    if (typeof raw === 'string' && (raw.includes('<!doctype html>') || raw.includes('<html>'))) {
      return {
        isOk: false,
        code: -1,
        msg: '接口不存在，后端未开发',
        data: null
      }
    }
    const { code, msg, data } = raw
    return {
      isOk: code === 200,
      code,
      msg,
      data
    }
  },
  error => {
    // The TV answers a rejected request with its own 4xx/5xx plus a `msg` saying
    // why (参数错误 / unknown site …). Replacing that with a generic string made
    // every failure look identical and hid the reason from the page.
    const body = error.response?.data
    const serverMsg = body && typeof body === 'object' && typeof body.msg === 'string' ? body.msg : ''
    if (error.response?.status === 403) {
      setPairingCode('')
      handleErrorTip(serverMsg || '配对码无效，请重新扫码配对')
    }
    return {
      isOk: false,
      code: error.response?.status ?? -99,
      msg: serverMsg || '网络请求失败',
      data: null
    }
  }
)

async function baseRequest(promise) {
  try {
    return await promise
  } catch (err) {
    let msg = '网络请求异常，请检查局域网连接'
    if (err.response) {
      msg = `同步失败: HTTP ${err.response.status}`
    }
    handleErrorTip(msg)
    return {
      isOk: false,
      code: -999,
      msg,
      data: null
    }
  }
}

export function httpGet(url, params = {}, config = {}) {
  return baseRequest(request.get(url, { params, ...config }))
}

export function httpPostText(url, body, config = {}) {
  return baseRequest(
    request.post(url, body, {
      headers: { 'Content-Type': TEXT_CONTENT_TYPE },
      ...config
    })
  )
}

export function httpPostJson(url, body, config = {}) {
  return baseRequest(
    request.post(url, body, {
      headers: { 'Content-Type': JSON_CONTENT_TYPE },
      ...config
    })
  )
}

export const api = {
  sendMovie(urlText) {
    return httpPostText('/api/movie', urlText)
  },
  async getCookie(site) {
    const res = await httpGet('/api/cookie', { site })
    return res.isOk ? (res.data ?? '') : ''
  },
  updateCookie(site, cookieData) {
    return httpPostJson('/api/cookie', { site, data: cookieData })
  },
  // Douyu's login is three fields (the page cookie plus the passport request's
  // LTP0 / dy_did), so its page reads and writes the session as a whole.
  async getDouyuCookie() {
    const res = await httpGet('/api/cookie/douyu')
    return res.isOk ? (res.data ?? { cookie: '', ltp0: '', did: '', state: 'none', renewable: false, expiry: '' }) : { cookie: '', ltp0: '', did: '', state: 'none', renewable: false, expiry: '' }
  },
  updateDouyuCookie(payload) {
    return httpPostJson('/api/cookie/douyu', payload)
  },
  refreshDouyuCookie(payload) {
    return httpPostJson('/api/cookie/douyu/refresh', payload)
  },
  async getDouyinCookie() {
    const res = await httpGet('/api/cookie/douyin')
    return res.isOk ? (res.data ?? { ttwid: '', cookie: '' }) : { ttwid: '', cookie: '' }
  },
  updateDouyinCookie(ttwid, cookieData) {
    return httpPostJson('/api/cookie/douyin', { ttwid, cookie: cookieData })
  },
  async getProxy() {
    const res = await httpGet('/api/proxy')
    return res.isOk ? (res.data ?? null) : null
  },
  saveProxy(proxyData) {
    return httpPostJson('/api/proxy', proxyData)
  },
  importIptv(iptvData) {
    return httpPostJson('/api/iptv', iptvData)
  },
  async getIptvHeaders() {
    const res = await httpGet('/api/iptv/headers')
    return res.isOk ? (res.data ?? null) : null
  },
  saveIptvHeaders(headerData) {
    return httpPostJson('/api/iptv/headers', headerData)
  },
  exportBackup() {
    return httpGet('/api/backup/export', {}, { responseType: FILE_RESPONSE_TYPE, downloadTag: 'purelive' })
  },
  importBackup(backupData) {
    return httpPostJson('/api/backup/import', backupData)
  },
  async fetchLogs ({ since = 0, category = '', keyword = '', limit = 500 } = {}) {
    const res = await httpGet('/api/log/stream', { since, category, keyword, limit })
    return res.isOk ? (res.data ?? { cursor: since, entries: [], truncated: false }) : { cursor: since, entries: [], truncated: false }
  },
  downloadLogs() {
    return httpGet('/api/log/download', {}, { responseType: FILE_RESPONSE_TYPE, downloadTag: 'pure_live_backup_logs' })
  },
  downloadDiagnostic() {
    return httpGet('/api/diagnostic/download', {}, { responseType: FILE_RESPONSE_TYPE, downloadTag: 'sutv_diagnostic' })
  },
  sendStreamer(streamName) {
    return httpPostText('/api/search/streamer', streamName)
  },
  sendRoom(roomId) {
    return httpPostText('/api/search/room', roomId)
  },
  async getDanmakuFilter() {
    const res = await httpGet('/api/danmaku_filter')
    return res.isOk ? (res.data ?? []) : []
  },
  updateDanmakuFilter(filters) {
    return httpPostText('/api/danmaku_filter', filters)
  },
  getTags() {
    return httpGet('/api/tags')
  },
  tagAction(payload) {
    return httpPostJson('/api/tags', payload)
  },
  clearLog() {
    return httpPostJson('/api/log/clear', {})
  },
  getVersion() {
    return httpGet('/api/version')
  },
  // TVBox 加固 jar 的网盘凭证：配置中心在电视上扫码会闪退，网页直接写
  // jar 的 prefs 是唯一可靠的输入路径。返回只含长度，不含 Cookie 明文。
  getPanCredentials() {
    return httpGet('/api/pan/credentials')
  },
  savePanCredential(provider, cookie) {
    return httpPostJson('/api/pan/credentials', { provider, cookie })
  },
  clearPanCredential(provider) {
    return httpPostJson('/api/pan/credentials', { provider, clear: true })
  },
  checkPanShare(url, password) {
    return httpPostJson('/api/pan/check', { url, password })
  },
  getPanDiagnostic() {
    return httpGet('/api/pan/diagnostic')
  },
  getConfigSnapshot() {
    return httpGet('/api/config/snapshot')
  },
  resetVodStats() {
    return httpPostJson('/api/vod/stats/reset', {})
  }
}
