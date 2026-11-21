import { h } from 'vue'
import { createRouter, createWebHistory, type RouteRecordRaw } from 'vue-router'

export const routes: RouteRecordRaw[] = [
  // shortcut: placeholder home page, replaced by the species views in Step 11
  { path: '/', component: { render: () => h('h1', 'Iris Explorer') } },
]

const router = createRouter({
  history: createWebHistory(import.meta.env.BASE_URL),
  routes,
})

export default router
