import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../../models/trade_models.dart';
import '../../services/state_service.dart';
import '../../services/trading_service.dart';

/// Versão compacta do Market Order do `TradingDrawer`. Exibida na AppBar
/// quando o botão C/V está ativo e o painel de trading está fechado.
///
/// Mantém apenas o volume (clicável para editar) e os botões Comprar/Vender,
/// reutilizando o volume persistido em `StateService.tradingVolume`.
class MiniMarketOrder extends StatefulWidget {
  const MiniMarketOrder({super.key});

  @override
  State<MiniMarketOrder> createState() => _MiniMarketOrderState();
}

class _MiniMarketOrderState extends State<MiniMarketOrder> {
  bool _sendingOrder = false;
  late int _volume;

  @override
  void initState() {
    super.initState();
    _volume = context.read<StateService>().tradingVolume;
  }

  Future<void> _editVolume() async {
    final state = context.read<StateService>();
    final controller = TextEditingController(text: _volume.toString());
    final result = await showDialog<int>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Volume da ordem', style: TextStyle(fontSize: 14)),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(fontSize: 14),
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: const InputDecoration(
            isDense: true,
            border: OutlineInputBorder(),
          ),
          onSubmitted: (text) =>
              Navigator.of(dialogContext).pop(int.tryParse(text)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancelar'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext)
                .pop(int.tryParse(controller.text)),
            child: const Text('OK'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (result == null || !mounted) return;
    final value = result < 1 ? 1 : result;
    setState(() => _volume = value);
    state.setTradingVolume(value);
  }

  Future<void> _executeOrder({required bool isBuy}) async {
    if (_sendingOrder) return;
    final state = context.read<StateService>();
    setState(() => _sendingOrder = true);

    try {
      final api = context.read<TradingApiService>();
      final result = await api.placeMarketOrder(MarketOrderRequest(
        symbol: state.symbol,
        volume: _volume.toDouble(),
        type: isBuy ? 'buy' : 'sell',
      ));
      if (result != null && !result.success && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Order failed: ${result.message}'),
            backgroundColor: Colors.red,
          ),
        );
      }
      await state.refreshTradingData();
      await state.refreshTradingHistory();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _sendingOrder = false);
    }
  }

  Future<void> _closeAllPositions() async {
    if (_sendingOrder) return;
    final state = context.read<StateService>();
    setState(() => _sendingOrder = true);

    try {
      final api = context.read<TradingApiService>();
      for (final pos in state.positions) {
        final result = await api.closePosition(pos.ticket);
        if (result != null && !result.success && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content:
                  Text('Failed to close ${pos.symbol}: ${result.message}'),
              backgroundColor: Colors.red,
            ),
          );
        }
      }
      await state.refreshTradingData();
      await state.refreshTradingHistory();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _sendingOrder = false);
    }
  }

  Widget _buildActionButton({
    required String label,
    required Color color,
    required VoidCallback onPressed,
  }) {
    return SizedBox(
      width: 68,
      height: 28,
      child: ElevatedButton(
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          disabledBackgroundColor: color.withValues(alpha: 0.5),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          minimumSize: const Size(0, 28),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
        ),
        onPressed: _sendingOrder ? null : onPressed,
        child: _sendingOrder
            ? const SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: Colors.white),
              )
            : Text(label),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tooltip(
            message: 'Volume da ordem (clique para editar)',
            child: InkWell(
              borderRadius: BorderRadius.circular(4),
              onTap: _sendingOrder ? null : _editVolume,
              child: Container(
                height: 28,
                constraints: const BoxConstraints(minWidth: 36),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFF3d3d3d),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  '$_volume',
                  style: const TextStyle(
                      fontSize: 12, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          _buildActionButton(
            label: 'Comprar',
            color: Colors.green,
            onPressed: () => _executeOrder(isBuy: true),
          ),
          const SizedBox(width: 4),
          Tooltip(
            message: 'Zerar todas as posições',
            child: _buildActionButton(
              label: 'Zerar',
              color: Colors.orange.shade700,
              onPressed: _closeAllPositions,
            ),
          ),
          const SizedBox(width: 4),
          _buildActionButton(
            label: 'Vender',
            color: Colors.red,
            onPressed: () => _executeOrder(isBuy: false),
          ),
        ],
      ),
    );
  }
}
