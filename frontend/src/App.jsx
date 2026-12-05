import { useState, useEffect } from 'react'
import './App.css'

function App() {
  const [items, setItems] = useState([])
  const [health, setHealth] = useState(null)
  const [form, setForm] = useState({ name: '', description: '' })
  const [loading, setLoading] = useState(false)
  const [error, setError] = useState(null)

  const fetchHealth = async () => {
    try {
      const res = await fetch('/api/health')
      const data = await res.json()
      setHealth(data)
    } catch {
      setHealth({ status: 'error', message: 'Cannot reach backend' })
    }
  }

  const fetchItems = async () => {
    try {
      const res = await fetch('/api/items')
      const data = await res.json()
      setItems(data)
    } catch {
      setError('Failed to load items')
    }
  }

  useEffect(() => {
    fetchHealth()
    fetchItems()
  }, [])

  const handleDelete = async (id) => {
    try {
      const res = await fetch(`/api/items/${id}`, { method: 'DELETE' })
      if (!res.ok) throw new Error('Failed to delete item')
      setItems(prev => prev.filter(item => item.id !== id))
    } catch (err) {
      setError(err.message)
    }
  }

  const handleSubmit = async (e) => {
    e.preventDefault()
    if (!form.name.trim()) return
    setLoading(true)
    setError(null)
    try {
      const res = await fetch('/api/items', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(form),
      })
      if (!res.ok) throw new Error('Failed to create item')
      const created = await res.json()
      setItems(prev => [...prev, created])
      setForm({ name: '', description: '' })
    } catch (err) {
      setError(err.message)
    } finally {
      setLoading(false)
    }
  }

  return (
    <div className="app">
      <header className="app-header">
        <h1>Kubernetes Sample App</h1>
        <div className={`health-badge ${health?.status === 'ok' ? 'healthy' : 'unhealthy'}`}>
          {health ? `Backend: ${health.message}` : 'Checking backend...'}
        </div>
      </header>

      <main className="app-main">
        <section className="add-item-section">
          <h2>Add New Item</h2>
          <form onSubmit={handleSubmit} className="item-form">
            <input
              type="text"
              placeholder="Item name"
              value={form.name}
              onChange={e => setForm(prev => ({ ...prev, name: e.target.value }))}
              required
            />
            <input
              type="text"
              placeholder="Description (optional)"
              value={form.description}
              onChange={e => setForm(prev => ({ ...prev, description: e.target.value }))}
            />
            <button type="submit" disabled={loading}>
              {loading ? 'Adding...' : 'Add Item'}
            </button>
          </form>
          {error && <p className="error">{error}</p>}
        </section>

        <section className="items-section">
          <h2>Items ({items.length})</h2>
          {items.length === 0 ? (
            <p className="empty">No items yet. Add one above!</p>
          ) : (
            <ul className="item-list">
              {items.map(item => (
                <li key={item.id} className="item-card">
                  <h3>{item.name}</h3>
                  {item.description && <p>{item.description}</p>}
                  <div className="item-footer">
                    <span className="item-id">ID: {item.id}</span>
                    <button className="delete-btn" onClick={() => handleDelete(item.id)}>Delete</button>
                  </div>
                </li>
              ))}
            </ul>
          )}
        </section>
      </main>
    </div>
  )
}

export default App
