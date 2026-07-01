#!/usr/bin/env bash
# ==============================================================================
# 闲鱼自动回复系统 - 本地开发调试启动脚本
# ==============================================================================
# 功能：
# 1. 检查系统环境（python3, node, npm）
# 2. 检查并启动 Docker 基础设施（mysql, redis）
# 3. 检查并停止冲突的 Docker 应用容器
# 4. 自动准备各服务环境（创建 .venv，安装依赖，生成 .env）
# 5. 按依赖顺序并行/串行启动所有服务，并带颜色前缀输出日志
# 6. 优雅捕获 Ctrl+C，逆序清理所有后台进程
# ==============================================================================

set -euo pipefail

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m'

# 工作目录
WORK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$WORK_DIR"

# 记录所有启动的后台进程 PID
declare -a SERVICE_PIDS=()
declare -a SERVICE_NAMES=()

# 优雅退出处理
cleanup() {
    echo -e "\n${YELLOW}[信息] 正在停止所有本地开发服务...${NC}"
    # 逆序杀掉所有子进程
    local len=${#SERVICE_PIDS[@]}
    for ((i=len-1; i>=0; i--)); do
        local pid=${SERVICE_PIDS[i]}
        local name=${SERVICE_NAMES[i]}
        # 尝试杀掉进程组
        if kill -0 -"$pid" 2>/dev/null; then
            echo -e "${YELLOW}[信息] 正在停止服务: ${name} (进程组 PID: ${pid})${NC}"
            kill -TERM -"$pid" 2>/dev/null || true
            # 等待进程组退出，最多等3秒
            local count=0
            while kill -0 -"$pid" 2>/dev/null && [ $count -lt 30 ]; do
                sleep 0.1
                count=$((count + 1))
            done
            if kill -0 -"$pid" 2>/dev/null; then
                echo -e "${RED}[警告] 服务 ${name} (进程组 PID: ${pid}) 未响应，强制杀掉${NC}"
                kill -9 -"$pid" 2>/dev/null || true
            fi
        elif kill -0 "$pid" 2>/dev/null; then
            echo -e "${YELLOW}[信息] 正在停止服务: ${name} (PID: ${pid})${NC}"
            kill -TERM "$pid" 2>/dev/null || true
            # 等待进程退出，最多等3秒
            local count=0
            while kill -0 "$pid" 2>/dev/null && [ $count -lt 30 ]; do
                sleep 0.1
                count=$((count + 1))
            done
            if kill -0 "$pid" 2>/dev/null; then
                echo -e "${RED}[警告] 服务 ${name} (PID: ${pid}) 未响应，强制杀掉${NC}"
                kill -9 "$pid" 2>/dev/null || true
            fi
        fi
    done
    echo -e "${GREEN}[成功] 所有本地开发服务已停止。${NC}"
    exit 0
}

# 绑定信号
trap cleanup SIGINT SIGTERM

# 打印带颜色的前缀日志函数
log_pipe() {
    local prefix="$1"
    local color="$2"
    while IFS= read -r line; do
        echo -e "${color}[${prefix}]${NC} ${line}"
    done
}

# 检查命令是否存在
check_cmd() {
    local cmd="$1"
    if ! command -v "$cmd" &>/dev/null; then
        echo -e "${RED}[错误] 未找到命令: ${cmd}，请先安装。${NC}"
        exit 1
    fi
}

# 1. 前置检查
echo -e "${CYAN}========== 1. 前置检查 ==========${NC}"
check_cmd python3
check_cmd node
check_cmd npm
check_cmd docker

# 检查本地端口占用并清理（排除 Docker 容器的进程）
echo -e "${BLUE}[检查] 检查本地端口占用 (8089/8090/8091/8092/9000/9001)...${NC}"
PORTS_TO_CHECK=(8089 8090 8091 8092 9000 9001)
for port in "${PORTS_TO_CHECK[@]}"; do
    # 查找占用该端口的本地进程 PID（排除 docker 进程）
    # 使用 lsof -t -i :$port 查找 PID
    pids=$(sudo lsof -t -i :"$port" 2>/dev/null || true)
    if [ -n "$pids" ]; then
        for pid in $pids; do
            # 检查该 PID 是否属于 docker 守护进程或 docker-proxy
            cmd_name=$(ps -p "$pid" -o comm= 2>/dev/null || true)
            if [[ "$cmd_name" =~ docker ]]; then
                # 排除 docker 代理进程
                continue
            fi
            echo -e "${YELLOW}[警告] 检测到本地进程 ${cmd_name} (PID: ${pid}) 占用端口 ${port}，正在停止它...${NC}"
            sudo kill -TERM "$pid" 2>/dev/null || true
            sleep 0.5
            if kill -0 "$pid" 2>/dev/null; then
                sudo kill -9 "$pid" 2>/dev/null || true
            fi
            echo -e "${GREEN}[成功] 已释放端口 ${port}${NC}"
        done
    fi
done

# 检查 Docker 基础设施容器是否在运行
echo -e "${BLUE}[检查] 检查 Docker 基础设施容器...${NC}"
# 检查 mysql 容器
if ! sudo docker ps --filter "name=xianyu-mysql" --filter "status=running" | grep -q "xianyu-mysql"; then
    echo -e "${YELLOW}[提示] xianyu-mysql 容器未运行，尝试启动...${NC}"
    sudo docker compose up -d mysql
fi

# 检查 redis 容器
if ! sudo docker ps --filter "name=xianyu-redis" --filter "status=running" | grep -q "xianyu-redis"; then
    echo -e "${YELLOW}[提示] xianyu-redis 容器未运行，尝试启动...${NC}"
    sudo docker compose up -d redis
fi

# 检查并停掉冲突的 Docker 应用容器
CONFLICT_CONTAINERS=("xianyu-backend-web" "xianyu-websocket" "xianyu-scheduler" "xianyu-frontend")
for container in "${CONFLICT_CONTAINERS[@]}"; do
    if sudo docker ps --filter "name=${container}" --filter "status=running" | grep -q "${container}"; then
        echo -e "${YELLOW}[警告] 检测到冲突的 Docker 容器 ${container} 正在运行，正在停止它...${NC}"
        sudo docker stop "${container}" >/dev/null
        echo -e "${GREEN}[成功] 已停止容器 ${container}${NC}"
    fi
done

echo -e "${GREEN}[成功] 前置检查通过，基础设施容器已就绪。${NC}"

# 2. 环境准备
echo -e "\n${CYAN}========== 2. 环境准备 ==========${NC}"

# 获取 backend-web/.env 中的数据库和 Redis 配置
BACKEND_ENV="backend-web/.env"
if [ ! -f "$BACKEND_ENV" ]; then
    echo -e "${RED}[错误] 未找到核心配置文件 ${BACKEND_ENV}，请确保其存在。${NC}"
    exit 1
fi

# 提取核心配置
MYSQL_HOST=$(grep -E "^MYSQL_HOST=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "localhost")
MYSQL_PORT=$(grep -E "^MYSQL_PORT=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "3306")
MYSQL_USER=$(grep -E "^MYSQL_USER=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "xianyu")
MYSQL_PASSWORD=$(grep -E "^MYSQL_PASSWORD=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "xianyu@2026")
MYSQL_DATABASE=$(grep -E "^MYSQL_DATABASE=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "xianyu_data")

REDIS_HOST=$(grep -E "^REDIS_HOST=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "localhost")
REDIS_PORT=$(grep -E "^REDIS_PORT=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "16379")
REDIS_PASSWORD=$(grep -E "^REDIS_PASSWORD=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "xianyu@2026")
REDIS_DB=$(grep -E "^REDIS_DB=" "$BACKEND_ENV" | cut -d'=' -f2- || echo "0")

# 准备 Python 服务环境的函数
prepare_python_service() {
    local dir="$1"
    local name="$2"
    echo -e "${BLUE}[准备] 正在配置 Python 服务: ${name}...${NC}"
    
    # 检查并创建虚拟环境
    if [ ! -d "${dir}/.venv" ]; then
        echo -e "${YELLOW}[提示] 创建虚拟环境: ${dir}/.venv...${NC}"
        python3 -m venv "${dir}/.venv"
        echo -e "${YELLOW}[提示] 安装依赖: ${dir}...${NC}"
        "${dir}/.venv/bin/pip" install --upgrade pip
        "${dir}/.venv/bin/pip" install -e "${dir}"
    fi

    # 检查并生成 .env 文件
    if [ ! -f "${dir}/.env" ]; then
        if [ -f "${dir}/.env.example" ]; then
            echo -e "${YELLOW}[提示] 从 .env.example 拷贝生成 ${dir}/.env...${NC}"
            cp "${dir}/.env.example" "${dir}/.env"
        else
            echo -e "${YELLOW}[提示] 生成最小 ${dir}/.env 配置...${NC}"
            cat > "${dir}/.env" <<EOF
ENVIRONMENT=development
LOG_LEVEL=INFO
SQL_ECHO=true
EOF
        fi
        
        # 替换/追加数据库和 Redis 配置（确保使用 backend-web/.env 的配置）
        # 先删除已有的相关配置项，避免重复
        local temp_env="${dir}/.env.tmp"
        grep -v -E "^(MYSQL_HOST|MYSQL_PORT|MYSQL_USER|MYSQL_PASSWORD|MYSQL_DATABASE|REDIS_HOST|REDIS_PORT|REDIS_PASSWORD|REDIS_DB)=" "${dir}/.env" > "$temp_env" || true
        
        # 追加最新的配置
        cat >> "$temp_env" <<EOF

# 自动同步自 backend-web/.env 的数据库与 Redis 配置
MYSQL_HOST=${MYSQL_HOST}
MYSQL_PORT=${MYSQL_PORT}
MYSQL_USER=${MYSQL_USER}
MYSQL_PASSWORD=${MYSQL_PASSWORD}
MYSQL_DATABASE=${MYSQL_DATABASE}
REDIS_HOST=${REDIS_HOST}
REDIS_PORT=${REDIS_PORT}
REDIS_PASSWORD=${REDIS_PASSWORD}
REDIS_DB=${REDIS_DB}
EOF
        mv "$temp_env" "${dir}/.env"
        echo -e "${GREEN}[成功] 已配置并同步 ${dir}/.env${NC}"
    fi
}

# 准备 Node.js 服务环境的函数
prepare_node_service() {
    local dir="$1"
    local name="$2"
    echo -e "${BLUE}[准备] 正在配置前端服务: ${name}...${NC}"
    if [ ! -d "${dir}/node_modules" ]; then
        echo -e "${YELLOW}[提示] 未检测到 node_modules，正在执行 npm install...${NC}"
        (cd "$dir" && npm install)
    fi
}

# 执行环境准备
prepare_python_service "backend-web" "backend-web"
prepare_python_service "websocket" "websocket"
prepare_python_service "scheduler" "scheduler"
prepare_python_service "promotion/backend" "promotion-backend"

prepare_node_service "frontend" "frontend"
prepare_node_service "promotion/frontend" "promotion-frontend"

echo -e "${GREEN}[成功] 所有服务环境准备完毕。${NC}"

# 3. 启动服务
echo -e "\n${CYAN}========== 3. 启动服务 ==========${NC}"

# 启动服务辅助函数
# 参数: 1:目录, 2:服务名, 3:启动命令, 4:端口, 5:颜色, 6:是否需要健康检查(true/false)
start_service() {
    local dir="$1"
    local name="$2"
    local cmd="$3"
    local port="$4"
    local color="$5"
    local check_health="$6"

    echo -e "${BLUE}[启动] 正在启动服务: ${name}...${NC}"
    
    # 开启 Job Control 使得子 shell 拥有独立的进程组
    # 这样 $pid 就是进程组的 PGID，且 exec 替换后，该进程组的主进程就是实际服务进程
    # 这样 kill -TERM -$pid 就能干净地杀掉整个服务及其所有子进程
    (set -m; cd "$dir" && eval "exec $cmd") 2>&1 | log_pipe "$name" "$color" &
    local pid=$!
    
    SERVICE_PIDS+=("$pid")
    SERVICE_NAMES+=("$name")
    
    # 检查进程是否成功启动
    sleep 0.5
    if ! kill -0 "$pid" 2>/dev/null; then
        echo -e "${RED}[警告] 服务 ${name} 启动失败，请检查日志。${NC}"
        return 0
    fi

    # 如果需要健康检查，等待服务就绪
    if [ "$check_health" = "true" ]; then
        echo -e "${BLUE}[检查] 等待服务 ${name} (端口: ${port}) 就绪...${NC}"
        local retries=30
        local success=false
        while [ $retries -gt 0 ]; do
            if curl -s -m 2 "http://localhost:${port}/health" | grep -q -i -E "(success|status|ok|true)"; then
                success=true
                break
            fi
            if ! kill -0 "$pid" 2>/dev/null; then
                echo -e "${RED}[警告] 服务 ${name} 在等待就绪期间崩溃退出。${NC}"
                return 0
            fi
            sleep 1
            retries=$((retries - 1))
        done

        if [ "$success" = "true" ]; then
            echo -e "${GREEN}[成功] 服务 ${name} 已就绪。${NC}"
        else
            echo -e "${RED}[警告] 服务 ${name} 启动超时（30秒未通过健康检查）。${NC}"
        fi
    else
        echo -e "${GREEN}[成功] 服务 ${name} 已启动 (PID: ${pid})。${NC}"
    fi
}

# 1. 启动 backend-web (8089)
start_service "backend-web" "backend-web" ".venv/bin/python main.py" "8089" "$GREEN" "true"

# 2. 启动 websocket (8090)
start_service "websocket" "websocket" ".venv/bin/python main.py" "8090" "$BLUE" "true"

# 3. 启动 scheduler (8091)
start_service "scheduler" "scheduler" ".venv/bin/python main.py" "8091" "$PURPLE" "true"

# 4. 启动 promotion/backend (8092)
start_service "promotion/backend" "promotion-backend" ".venv/bin/python main.py" "8092" "$CYAN" "true"

# 5. 启动 frontend (9000)
start_service "frontend" "frontend" "npm run dev" "9000" "$YELLOW" "false"

# 6. 启动 promotion/frontend (9001)
start_service "promotion/frontend" "promotion-frontend" "npm run dev" "9001" "$NC" "false"

echo -e "\n${GREEN}==============================================================================${NC}"
echo -e "${GREEN}[成功] 所有服务已成功启动！${NC}"
echo -e "${GREEN}[信息] 前端访问地址: http://localhost:9000${NC}"
echo -e "${GREEN}[信息] 推广前端地址: http://localhost:9001${NC}"
echo -e "${GREEN}[信息] 按 Ctrl+C 可以优雅停止所有服务并退出。${NC}"
echo -e "${GREEN}==============================================================================\n${NC}"

# 保持脚本运行，等待子进程
wait
