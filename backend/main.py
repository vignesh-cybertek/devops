from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel
from typing import List, Optional
import uuid
import psycopg2
import psycopg2.extras
import os

DB_HOST = os.environ.get("DB_HOST", "postgres-service")
DB_PORT = os.environ.get("DB_PORT", "5432")
DB_NAME = os.environ.get("DB_NAME", "itemsdb")
DB_USER = os.environ.get("DB_USER", "itemsuser")
DB_PASS = os.environ.get("DB_PASS", "itemspass")

app = FastAPI(title="Kubernetes Sample App API")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


def get_db():
    return psycopg2.connect(
        host=DB_HOST,
        port=DB_PORT,
        dbname=DB_NAME,
        user=DB_USER,
        password=DB_PASS,
        cursor_factory=psycopg2.extras.RealDictCursor,
    )


def init_db():
    with get_db() as conn:
        with conn.cursor() as cur:
            cur.execute(
                """CREATE TABLE IF NOT EXISTS items (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    description TEXT NOT NULL DEFAULT ''
                )"""
            )
            cur.execute("SELECT COUNT(*) FROM items")
            if cur.fetchone()["count"] == 0:
                seed = [
                    ("1", "Learn Kubernetes", "Study K8s deployments, services, and ingress"),
                    ("2", "Build Docker Images", "Containerize apps with multi-stage Dockerfiles"),
                    ("3", "Deploy with kubectl", "Use kubectl to manage workloads in a cluster"),
                ]
                cur.executemany(
                    "INSERT INTO items (id, name, description) VALUES (%s, %s, %s)", seed
                )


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
        with conn.cursor() as cur:
            cur.execute("SELECT id, name, description FROM items")
            return cur.fetchall()


@app.post("/api/items", response_model=Item, status_code=201)
def create_item(item: ItemCreate):
    new_item = {"id": str(uuid.uuid4()), "name": item.name, "description": item.description or ""}
    with get_db() as conn:
        with conn.cursor() as cur:
            cur.execute(
                "INSERT INTO items (id, name, description) VALUES (%(id)s, %(name)s, %(description)s)",
                new_item,
            )
    return new_item


@app.delete("/api/items/{item_id}", status_code=204)
def delete_item(item_id: str):
    with get_db() as conn:
        with conn.cursor() as cur:
            cur.execute("DELETE FROM items WHERE id = %s", (item_id,))
            if cur.rowcount == 0:
                raise HTTPException(status_code=404, detail="Item not found")
