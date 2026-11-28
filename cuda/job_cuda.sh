#!/bin/bash
#SBATCH --job-name=sir-cuda
#SBATCH --partition=gpu-4-a100
#SBATCH --gres=gpu:1
#SBATCH --cpus-per-task=4
#SBATCH --time=0-0:30
#SBATCH --output=sir-cuda-%j.out
#SBATCH --error=sir-cuda-%j.err
#
# Versão CUDA no NPAD (~7 min, quase tudo na sequencial):
#   1) compila a sequencial (referência) e a CUDA com 4 formatos de bloco
#      (a entrega usa 16 x 16; os outros são cópias com só a linha dim3 threads trocada)
#   2) valida contra a sequencial (validar.sh)
#   3) mede N = 1024 a 16384, 500 iterações, 3 repetições -> resultados.csv
#      (a sequencial só até 8192: o 16384 levaria ~6 min por execução)
#   4) perfil nsys em N = 8192: tempo de kernel x tempo de cópia
# Submeter de dentro da pasta cuda/:   sbatch job_cuda.sh

echo "Nó: $(hostname) | Início: $(date)"

# 1) Compilação. A sequencial usa o mesmo GCC do job_sequencial.sh; ele é descarregado
#    antes do nvcc, que não aceita GCC acima do 13.
module load compilers/gnu/14.2.0
gcc --version | head -n 1
gcc -O3 -std=c11 -Wall -o ../sequencial/sir_seq ../sequencial/sir_seq.c || exit 1
module unload compilers/gnu/14.2.0

module load compilers/nvidia/nvhpc/24.11
nvidia-smi --query-gpu=name,memory.total --format=csv,noheader
nvcc --version | grep release
BLOCOS="16x16 8x8 32x8 32x32"
for b in $BLOCOS; do
    bx=${b%x*}; by=${b#*x}
    sed "s/dim3 threads(16, 16);/dim3 threads($bx, $by);/" sir_cuda.cu > cuda_$b.cu
    nvcc -O3 -arch=sm_80 -o cuda_$b cuda_$b.cu || exit 1
    rm cuda_$b.cu
done
cp cuda_16x16 sir_cuda

# carrega o kernel ao criar o contexto, e não no primeiro lançamento (dentro do cronômetro)
export CUDA_MODULE_LOADING=EAGER

# 2) Testes de corretude, inclusive o 6 (CSV e imagem idênticos aos da sequencial)
bash ../sequencial/validar.sh ./sir_cuda ../sequencial/sir_seq || exit 1

# 3) Bateria (sem PREFIXO_SAIDA, para não medir gravação de arquivos)
ITERACOES=500
medir() { # uso: medir versao bloco N rep comando...  -> uma linha do CSV
    local versao=$1 bloco=$2 n=$3 rep=$4
    shift 4
    "$@" "$n" "$ITERACOES" | awk -F'[=:|]' -v v="$versao" -v b="$bloco" -v n="$n" -v it="$ITERACOES" -v r="$rep" '
        /^Estado final/       { s = $3 + 0; i = $5 + 0; rr = $7 + 0 }
        /^Tempo da simula/    { t = $NF + 0 }
        /^Tempo de transfer/  { c = $NF + 0 }
        END { printf "%s,%s,%d,%d,%d,%.6f,%s,%d,%d,%d\n", v, b, n, it, r, t, (c == "" ? "" : sprintf("%.6f", c)), s, i, rr }'
}
ARQUIVO=resultados.csv
echo "versao,bloco,n,iteracoes,repeticao,tempo_s,transferencia_s,s,i,r" > "$ARQUIVO"
for N in 1024 2048 4096 8192 16384; do
    for REP in 1 2 3; do
        if [ "$N" -le 8192 ]; then
            medir sequencial - "$N" "$REP" ../sequencial/sir_seq >> "$ARQUIVO"
        fi
        for b in $BLOCOS; do
            medir cuda "$b" "$N" "$REP" ./cuda_$b >> "$ARQUIVO"
        done
    done
done
cat "$ARQUIVO"

# Estado final: deve haver uma única combinação (S, I, R) por N, em todas as versões e blocos
echo "Estados finais distintos por N (esperado: 1 em cada):"
awk -F, 'NR > 1 { k[$3 "," $8 "," $9 "," $10] = 1 } END { for (x in k) { split(x, a, ","); q[a[1]]++ } for (n in q) print "N = " n ": " q[n] }' "$ARQUIVO" | sort -t= -k2 -n

# 4) Perfil da GPU (Nsight Systems): separa kernel, cópias e chamadas da API
nsys profile -o perfil_8192 --force-overwrite true ./sir_cuda 8192 "$ITERACOES" > /dev/null
nsys stats --report cuda_gpu_kern_sum,cuda_gpu_mem_time_sum,cuda_api_sum --format csv \
    --output perfil_8192 --force-overwrite true perfil_8192.nsys-rep > /dev/null
ls perfil_8192_*.csv
echo "Fim: $(date)"
