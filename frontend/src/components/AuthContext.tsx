import React, { createContext, useContext, useState, useEffect, useCallback } from 'react'
import { useQueryClient } from '@tanstack/react-query'
import { SESSION_EXPIRED } from '../api/client'
import { login as apiLogin, logout as apiLogout, getMe } from '../api/endpoints'
import { normalizeAuthUser, type AuthUser } from '../utils/security'

interface AuthCtx { user: AuthUser | null; loading: boolean; login: (id: string, pw: string) => Promise<void>; logout: () => Promise<void> }

const Ctx = createContext<AuthCtx>(null!)
export const useAuth = () => useContext(Ctx)

export function AuthProvider({ children }: { children: React.ReactNode }) {
  const [user, setUser] = useState<AuthUser | null>(null)
  const [loading, setLoading] = useState(true)
  const qc = useQueryClient()

  const syncSession = useCallback(async () => {
    try {
      const me = normalizeAuthUser(await getMe())
      setUser(me)
      if (!me) qc.clear()
    } catch {
      setUser(null)
    }
  }, [qc])

  useEffect(() => {
    let active = true
    const onExpire = () => {
      setUser(null)
      qc.clear()
    }
    const onFocus = () => {
      if (user) void syncSession()
    }
    try {
      // Discard any token left behind by the previous frontend.
      localStorage.removeItem('token')
    } catch {
      // Web sessions do not require access to browser storage.
    }
    window.addEventListener(SESSION_EXPIRED, onExpire)
    window.addEventListener('focus', onFocus)
    getMe()
      .then(me => { if (active) setUser(normalizeAuthUser(me)) })
      .catch(() => { if (active) setUser(null) })
      .finally(() => { if (active) setLoading(false) })
    return () => {
      active = false
      window.removeEventListener(SESSION_EXPIRED, onExpire)
      window.removeEventListener('focus', onFocus)
    }
  }, [qc, syncSession, user])

  const login = async (identifier: string, password: string) => {
    await apiLogin(identifier, password)
    const me = normalizeAuthUser(await getMe())
    if (!me) {
      await apiLogout().catch(() => undefined)
      throw new Error('Unsupported account role for web dashboard')
    }
    setUser(me)
    qc.clear()
  }

  const logout = async () => {
    try {
      await apiLogout()
    } finally {
      // Always wipe local session & cached data even if server logout errors on a shared machine.
      setUser(null)
      qc.clear()
    }
  }

  return <Ctx.Provider value={{ user, loading, login, logout }}>{children}</Ctx.Provider>
}
