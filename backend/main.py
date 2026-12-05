from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel
from typing import List, Optional
import uuid
import sqlite3
import os

DB_PATH = os.path.join(os.path.dirname(__file__), "items.db")

app = FastAPI(title="Kubernetes Sample App API")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


def get_db():
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn


def init_db():
    with get_db() as conn:
        conn.execute(
            """CREATE TABLE IF NOT EXISTS items (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT ''
            )"""
        )
        if conn.execute("SELECT COUNT(*) FROM items").fetchone()[0] == 0:
            seed = [
                ("1", "Learn Kubernetes", "Study K8s deployments, services, and ingress"),
                ("2", "Build Docker Images", "Containerize apps with multi-stage Dockerfiles"),
                ("3", "Deploy with kubectl", "Use kubectl to manage workloads in a cluster"),
            ]
            conn.executemany("INSERT INTO items VALUES (?, ?, ?)", seed)


init_db()


class ItemCreate(BaseModel):
    name: str
    description: Optional[str] = ""


class Item(BaseModel):
    id: str
    name: str
    description: str


@app.get("/api/health")
def health_check():
    return {"status": "ok", "message": "Backend is running"}


@app.get("/api/items", response_model=List[Item])
def get_items():
    with get_db() as conn:
        rows = conn.execute("SELECT id, name, description FROM items").fetchall()
    return [dict(r) for r in rows]


@app.post("/api/items", response_model=Item, status_code=201)
def create_item(item: ItemCreate):
    new_item = {"id": str(uuid.uuid4()), "name": item.name, "description": item.description or ""}
    with get_db() as conn:
        conn.execute("INSERT INTO items VALUES (:id, :name, :description)", new_item)
    return new_item


@app.delete("/api/items/{item_id}", status_code=204)
def delete_item(item_id: str):
    with get_db() as conn:
        result = conn.execute("DELETE FROM items WHERE id = ?", (item_id,))
    if result.rowcount == 0:
        raise HTTPException(status_code=404, detail="Item not found")
