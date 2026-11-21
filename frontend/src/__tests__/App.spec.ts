import { describe, it, expect } from 'vitest'
import { mount } from '@vue/test-utils'
import { createMemoryHistory, createRouter } from 'vue-router'

import App from '../App.vue'
import { routes } from '../router'

describe('App', () => {
  it('renders the home route', async () => {
    const router = createRouter({ history: createMemoryHistory(), routes })
    await router.push('/')

    const wrapper = mount(App, { global: { plugins: [router] } })

    expect(wrapper.text()).toBe('Iris Explorer')
  })
})
