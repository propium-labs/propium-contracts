# Config in ~/.config/propium/contracts.env (600): POOL_MANAGER, USDC, WHYPE, OWNER, FEED_SIGNER, KEEPER, params.
# Deployer = Foundry keystore account `propium-deployer` (cast wallet import propium-deployer --interactive).
ENV ?= $(HOME)/.config/propium/contracts.env
RPC = $$(grep ^ELYSIUM_RPC_URL $(HOME)/.config/propium/alchemy.env | cut -d= -f2-)

test:
	forge test

plan:
	set -a; . $(ENV); set +a; forge script script/Deploy.s.sol --rpc-url $(RPC) --account propium-deployer

deploy:
	set -a; . $(ENV); set +a; forge script script/Deploy.s.sol --rpc-url $(RPC) --account propium-deployer --broadcast --verify --verifier sourcify

.PHONY: test plan deploy
